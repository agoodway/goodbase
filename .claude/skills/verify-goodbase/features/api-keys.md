# API keys

A member creates and revokes their own API keys for the current account. A key's token is shown once, when it is created.

## Sub-features

- `api-keys-list` shows the member's keys in this account: name, access, key prefix, status, last use and expiry.
- `api-keys-create` makes a key and shows its token once.
- `api-keys-revoke` revokes a key, which stops it working at once.

## How to get to it (user POV)

- Sidebar "API keys" on any account page (`#sidebar-api-keys`).
- `/dashboard/accounts/<slug>/api-keys`, and `/dashboard/accounts/<slug>/api-keys/new` for the form.

## Driving it with scripts/ui

Preconditions: signed in as the seed user (see [log-in](./log-in.md)), then `$S/ui goto /dashboard`. A fresh instance has no keys.

- **Open from the sidebar.** `$S/ui click '#sidebar-api-keys'`; `$S/ui url` ends in `/dashboard/accounts/acme-corp/api-keys` and `$S/ui count '#api-keys-empty'` prints `1`.
- **Create.** `$S/ui click '#new-api-key'`, `$S/ui fill '#api_key_name' 'Verify run'`, `$S/ui click '#api_key_scopes_api_write'` (Read is already ticked), `$S/ui select '#api_key_expires_in' 30`, `$S/ui click 'role=button[name="Create key"]'`. `$S/ui text '#api-key-token-title'` prints `Your new API key`.
- **Token works.** `TOKEN=$($S/ui attr '#api-key-token' value)` into a shell variable only; `curl -H "Authorization: Bearer $TOKEN" $BASE_URL/api/v1/me` answers 200 with `data.account.slug` `acme-corp`.
- **Shown once.** `$S/ui click '#dismiss-api-key-token'`, reload the page; `$S/ui count '#api-key-token'` prints `0`. `select name, scopes, status, length(token_hash) from api_keys` shows the row with a 44-character hash.
- **Revoke.** The Revoke link (`[id^="revoke-"]`) opens a browser confirm, which `ui click` dismisses. Accept it with a Playwright script over `CDP_PORT` (from `instance.env`): `page.once('dialog', d => d.accept())` before the click. The status badge (`[id^="api-key-status-"]`) reads `Revoked`, the link is gone, and the same `curl` answers 401.
- **Per account.** `$S/ui goto /dashboard/accounts/globex-industries/api-keys` shows `#api-keys-empty`: keys belong to one membership.

## Gotchas

- Never write the token to the run folder. Do not screenshot or snapshot the page while the token dialog is open.
- A member whose roles lack `api_keys:use` is redirected to the account dashboard and has no sidebar link. The seed user holds it in both accounts.
- A member who holds `api_keys:manage` (Admin and Owner, by default) also sees `#account-api-keys-section`, listing every member's keys with a Revoke link (`#revoke-any-<id>`).
