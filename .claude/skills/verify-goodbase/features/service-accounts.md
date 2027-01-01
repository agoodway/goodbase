---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/live/service_accounts_live.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/live/service_account_*.ex"
  - "app/apps/goodbase/lib/goodbase/service_accounts.ex"
  - "app/apps/goodbase/lib/goodbase/service_accounts/**"
---

# Service accounts

A service account is an identity for a script or service in one account. Someone who may manage service accounts creates it, chooses its permissions and gives it API keys or OAuth clients. A key or client secret is shown once, when it is created.

## Sub-features

- `service-accounts-list` shows the account's service accounts and their status.
- `service-accounts-create` makes a service account with a name and a purpose, and no permissions.
- `service-accounts-permissions` changes its permissions and shows which apply to API keys and which to background work.
- `service-accounts-widening` warns, before saving, that live keys will gain an added permission.
- `service-accounts-key` makes an API key and shows it once.
- `service-accounts-oauth-client` makes an OAuth client, shows its ID and secret once, and the client gets access tokens with them.
- `service-accounts-pause` suspends the service account, which pauses its keys, and resumes it, which makes them work again.
- `service-accounts-revoke-key` stops one key for good.
- `service-accounts-revoke` stops the service account and all its keys for good.

## How to get to it (user POV)

- Sidebar "Service accounts" on any account page (`#sidebar-service-accounts`).
- `/dashboard/accounts/<slug>/service-accounts`, then a name in the list.
- `/dashboard/accounts/<slug>/service-accounts/new` for the form.

## Driving it with scripts/ui

Preconditions:

- Baseline state on a fresh `launch`: `$S/sql "select count(*) from service_accounts"` prints `0`. Load `BASE_URL` as the [README](./README.md#baseline-preconditions) says.
- Signed in as the seed user: `$S/sign-in user@example.com` prints `sign-in: signed in as user@example.com`. Run `$S/ui goto /dashboard`.
- Define the key check once: `me(){ curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $1" $BASE_URL/api/v1/me; }`. `me <key>` prints the HTTP status of `/api/v1/me`.

- **Open from the sidebar.** Run `$S/ui click '#sidebar-service-accounts'`, which prints a URL ending in `/dashboard/accounts/acme-corp/service-accounts`. `$S/ui wait '#service-accounts-empty'` exits 0.
- **Create.** Run `$S/ui click '#new-service-account'`, `$S/ui fill '#service-account-form input[name$="[name]"]' 'Verify export'`, `$S/ui fill '#service-account-form [name$="[purpose]"]' 'Checks the API'` and `$S/ui click 'role=button[name="Create service account"]'`. `$S/ui text '#service-account-name'` prints `Verify export` and `$S/ui count '#service-account-permissions-empty'` prints `1`.
- **Permissions.** Run `$S/ui click '#change-service-account-permissions'`, `$S/ui click '#service-grant-files-view'`, `$S/ui fill '#service-account-permissions-form [name$="[reason]"]' 'Reads files'` and `$S/ui click 'role=button[name="Save permissions"]'`. `$S/ui text '#permission-external-files-view'` prints `ALLOWED` and `$S/ui text '#permission-internal-files-view'` prints `NOT ALLOWED`.
- **Key.** Run `$S/ui click '#new-service-account-key'`, `$S/ui fill '#service-account-key-form input[name$="[name]"]' 'Verify key'` (`api:read` is already ticked), `$S/ui select '#service-account-key-form select' 30` and `$S/ui click 'role=button[name="Create key"]'`. Read the key into a shell variable only: `KEY=$($S/ui attr '#service-account-secret' value)`. `echo "${KEY:0:6}"` prints `sk_sa_`.
- **Shown once.** Run `$S/ui click '#dismiss-service-account-secret'`, then reload with `$S/ui goto "$($S/ui url)"`. `$S/ui count '#service-account-secret'` prints `0`.
- **Key works.** `me "$KEY"` prints `200`, and `curl -s -H "Authorization: Bearer $KEY" $BASE_URL/api/v1/me | jq -c '[.data.principal_kind, .data.service_account.name, .data.account.slug, .data.permissions]'` prints `["service_account","Verify export","acme-corp",["files:view"]]`.
- **Pause.** Run `$S/ui click '#suspend-service-account'`, `$S/ui fill '#service-account-lifecycle-form [name$="[reason]"]' Pause` and `$S/ui click '#service-account-lifecycle-confirm'`. `$S/ui wait '#service-account-suspended'` exits 0, `$S/ui text '[id^="service-key-status-"]'` prints `PAUSED` and `me "$KEY"` prints `401`.
- **Resume.** Run `$S/ui click '#resume-service-account'`, `$S/ui fill '#service-account-lifecycle-form [name$="[reason]"]' Resume` and `$S/ui click '#service-account-lifecycle-confirm'`. `$S/ui count '#service-account-suspended'` prints `0`, `$S/ui text '[id^="service-key-status-"]'` prints `ACTIVE` and `me "$KEY"` prints `200`.
- **Revoke a key.** The `Support` button covers the last row's Revoke button, so use the keyboard: run `$S/ui focus '[id^="revoke-service-key-"]'` and `$S/ui press Enter`, which opens a dialog, then `$S/ui click 'role=button[name="Revoke key"]'`. `$S/ui text '[id^="service-key-status-"]'` prints `REVOKED`, `$S/ui count '[id^="revoke-service-key-"]'` prints `0` and `me "$KEY"` prints `401`.
- **OAuth client.** Run `$S/ui click '#new-service-account-key'`, `$S/ui click '#service-key-kind-oauth-client'`, `$S/ui fill '#service-account-key-form input[name$="[name]"]' 'Verify client'` and `$S/ui click 'role=button[name="Create client"]'`. Read `ID=$($S/ui attr '#service-account-client-id' value)` and `CLIENT_SECRET=$($S/ui attr '#service-account-secret' value)` into shell variables only; `echo "${CLIENT_SECRET:0:9}"` prints `gbsa_sec_`. Run `TOKEN=$(curl -s -u "$ID:$CLIENT_SECRET" -d grant_type=client_credentials -d scope=api:read -d resource=$BASE_URL/api/v1 $BASE_URL/oauth/token)`. `echo "$TOKEN" | jq -c '{access: (.access_token != null), expires_in, refresh: (.refresh_token != null)}'` prints `{"access":true,"expires_in":900,"refresh":false}`. Run `OT=$(echo "$TOKEN" | jq -r .access_token)`. `curl -s -H "Authorization: Bearer $OT" $BASE_URL/api/v1/me | jq -c '[.data.principal_kind, .data.credential.kind]'` prints `["service_account","oauth_client"]`. Run `$S/ui click '#dismiss-service-account-secret'`, `$S/ui focus '[id^="revoke-service-key-"]'`, `$S/ui press Enter` and `$S/ui click 'role=button[name="Revoke client"]'`. `curl -s -o /dev/null -w '%{http_code}\n' -u "$ID:$CLIENT_SECRET" -d grant_type=client_credentials -d scope=api:read -d resource=$BASE_URL/api/v1 $BASE_URL/oauth/token` prints `401`, the same request without `-o /dev/null` answers `"error":"invalid_client"`, and `me "$OT"` prints `401`.
- **Widening.** Make a second key: run `$S/ui click '#new-service-account-key'`, `$S/ui fill '#service-account-key-form input[name$="[name]"]' 'Second key'`, `$S/ui select '#service-account-key-form select' 30`, `$S/ui click 'role=button[name="Create key"]'`, `KEY2=$($S/ui attr '#service-account-secret' value)` and `$S/ui click '#dismiss-service-account-secret'`. Run `$S/ui click '#change-service-account-permissions'` and `$S/ui click '#service-grant-files-upload'`. `$S/ui text '#service-account-widening'` contains `Everyone who holds one can use the added permissions as soon as you save` and `files:upload`. Run `$S/ui fill '#service-account-permissions-form [name$="[reason]"]' 'Uploads files'` and `$S/ui click 'role=button[name="Save permissions"]'`. `curl -s -H "Authorization: Bearer $KEY2" $BASE_URL/api/v1/me | jq -c .data.permissions` prints `["files:upload","files:view"]`.
- **Revoke the service account.** Run `$S/ui click '#revoke-service-account'`, `$S/ui fill '#service-account-lifecycle-form [name$="[reason]"]' Done` and `$S/ui click '#service-account-lifecycle-confirm'`. `$S/ui wait '#service-account-revoked'` exits 0, `$S/ui count '#new-service-account-key'` prints `0` and `me "$KEY2"` prints `401`.
- **Side effect.** `$S/sql "select name, kind, status, length(secret_hash) > 0 from service_account_credentials order by inserted_at"` prints `Verify key|api_key|revoked|t`, `Verify client|oauth_client|revoked|t` and `Second key|api_key|revoked|t`, one per line. `$S/sql "select string_agg(action, ',' order by inserted_at) from service_account_events"` prints `created,permissions,credential_created,suspended,resumed,credential_revoked,credential_created,credential_revoked,credential_created,permissions,revoked`, and `$S/sql "select count(*) from service_account_events where details ? 'widened_permissions'"` prints `1`.
- **Per account.** Run `$S/ui goto /dashboard/accounts/globex-industries/service-accounts`. `$S/ui count '#service-accounts-empty'` prints `1`.
- **Proof.** Never snapshot or screenshot while a key or secret is on screen. Right after **Create**, run `$S/ui snapshot service-accounts/01-created.aria.txt` and `$S/ui screenshot service-accounts/01-created.png`; after **Permissions**, the same two commands with `02-permissions`; after **Pause**, with `03-paused`; after **Revoke a key**, with `04-key-revoked`; after **Revoke the service account**, with `05-revoked`. Save the **Side effect** outputs by running its commands again with ` >> "$RUN_DIR/service-accounts/06-rows.txt"` appended.

## Gotchas

- Never write the key or client secret to the run folder. Do not screenshot or snapshot the page while the key dialog is open.
- The status badges print in capitals.
- The `Support` chat button is fixed to the bottom right and covers the Revoke button of the last credential row, so a `ui click` on it times out. Focus it and press Enter, as the steps do.
- The form only offers permissions that the installation allows for service accounts. A fresh instance offers three `files:` permissions for API keys and none for background work.
- Only Owner may manage service accounts by default. Others have no sidebar link, and the page is closed while impersonating.
