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

Preconditions: signed in as the seed user (see [log-in](./log-in.md)), then `$S/ui goto /dashboard`. A fresh instance has no service accounts. `BASE_URL` and `DB` come from `<run folder>/instance.env`.

- **Open from the sidebar.** `$S/ui click '#sidebar-service-accounts'` and `$S/ui wait '#service-accounts-empty'`. `$S/ui url` ends in `/dashboard/accounts/acme-corp/service-accounts`.
- **Create.** `$S/ui click '#new-service-account'`, `$S/ui fill '#service-account-form input[name$="[name]"]' 'Verify export'`, `$S/ui fill '#service-account-form [name$="[purpose]"]' 'Checks the API'`, `$S/ui click 'role=button[name="Create service account"]'`. `$S/ui text '#service-account-name'` prints `Verify export` and `$S/ui count '#service-account-permissions-empty'` prints `1`.
- **Permissions.** `$S/ui click '#change-service-account-permissions'`, `$S/ui click '#service-grant-files-view'`, `$S/ui fill '#service-account-permissions-form [name$="[reason]"]' 'Reads files'`, `$S/ui click 'role=button[name="Save permissions"]'`. `$S/ui text '#permission-external-files-view'` prints `ALLOWED` and `$S/ui text '#permission-internal-files-view'` prints `NOT ALLOWED`.
- **Key.** `$S/ui click '#new-service-account-key'`, `$S/ui fill '#service-account-key-form input[name$="[name]"]' 'Verify key'` (`api:read` is already ticked), `$S/ui select '#service-account-key-form select' 30`, `$S/ui click 'role=button[name="Create key"]'`. Read it into a shell variable only: `KEY=$($S/ui attr '#service-account-secret' value)`. It starts with `sk_sa_`.
- **Shown once.** `$S/ui click '#dismiss-service-account-secret'`, then reload the page with `$S/ui goto "$($S/ui url)"`. `$S/ui count '#service-account-secret'` prints `0`.
- **Key works.** `curl -s -H "Authorization: Bearer $KEY" $BASE_URL/api/v1/me` answers 200 with `data.principal_kind` `service_account`, `data.service_account.name` `Verify export`, `data.account.slug` `acme-corp` and `data.permissions` `["files:view"]`.
- **Pause.** `$S/ui click '#suspend-service-account'`, `$S/ui fill '#service-account-lifecycle-form [name$="[reason]"]' Pause`, `$S/ui click '#service-account-lifecycle-confirm'`. `$S/ui wait '#service-account-suspended'` finds the notice, the key's badge (`[id^="service-key-status-"]`) reads `PAUSED`, and the same `curl` answers 401.
- **Resume.** The same steps with `#resume-service-account`. The same key answers 200 again.
- **Revoke a key.** `$S/ui click '[id^="revoke-service-key-"]'` opens a dialog. `$S/ui click 'role=button[name="Revoke key"]'` confirms it. The badge reads `REVOKED`, the Revoke button is gone and the `curl` answers 401.
- **OAuth client.** `$S/ui click '#new-service-account-key'`, `$S/ui click '#service-key-kind-oauth-client'`, fill the name as in **Key**, `$S/ui click 'role=button[name="Create client"]'`. Read `ID=$($S/ui attr '#service-account-client-id' value)` and `CLIENT_SECRET=$($S/ui attr '#service-account-secret' value)` into shell variables only; the secret starts with `gbsa_sec_`. `curl -s -u "$ID:$CLIENT_SECRET" -d grant_type=client_credentials -d scope=api:read -d resource=$BASE_URL/api/v1 $BASE_URL/oauth/token` answers an `access_token`, an `expires_in` of at most 900 and no `refresh_token`. `/api/v1/me` with that token reports `service_account` and a credential of kind `oauth_client`. Dismiss the dialog as in **Shown once**. Then revoke it: `$S/ui click '[id^="revoke-service-key-"]'` and `$S/ui click 'role=button[name="Revoke client"]'`. The same token request now answers 401 with `invalid_client`, and `/api/v1/me` with the old token answers 401.
- **Widening.** Make a second key as in **Key**. Open the permissions form and tick `#service-grant-files-upload`. `$S/ui text '#service-account-widening'` warns that everyone who holds a key can use `files:upload` as soon as you save. Give a reason and save. The second key's `/api/v1/me` lists `files:upload` and `files:view`.
- **Revoke the service account.** `$S/ui click '#revoke-service-account'`, give a reason and confirm as in **Pause**. `$S/ui wait '#service-account-revoked'` finds the notice, `$S/ui count '#new-service-account-key'` prints `0`, and the second key answers 401.
- **Side effect.** In the run's database, `select name, kind, scopes, status, length(secret_hash) from service_account_credentials order by inserted_at` shows three rows, of kind `api_key`, `oauth_client` and `api_key`. All are `revoked`, with a hash and no secret text. `select action, details from service_account_events order by inserted_at` lists every step, with `widened_permissions` on the second permission change.
- **Per account.** `$S/ui goto /dashboard/accounts/globex-industries/service-accounts` shows `#service-accounts-empty`.
- **Proof.** Snapshot and screenshot the page after each change, into `service-accounts/`.

## Gotchas

- Never write the key or client secret to the run folder. Do not screenshot or snapshot the page while the key dialog is open.
- The status badges print in capitals.
- The `Support` chat button can cover the Revoke button of the last key when the permissions table has two or more rows, and the click then times out. Revoke the key before adding the second permission, as above.
- The form only offers permissions that the installation allows for service accounts. A fresh instance offers three `files:` permissions for API keys and none for background work.
- Only Owner may manage service accounts by default. Others have no sidebar link, and the page is closed while impersonating.
