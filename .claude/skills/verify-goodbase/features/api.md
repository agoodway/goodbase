# JSON API

Programs call `/api/v1` with an API key. The API describes itself as an OpenAPI document with a Swagger UI page.

## Sub-features

- `api-me` tells a key's holder which user, account and permissions the key stands for.
- `api-auth` refuses a missing, malformed, revoked or expired key with 401, and a key whose member lacks `api_keys:use` with 403.
- `api-access` refuses an action whose scope the key lacks with 403 and `WWW-Authenticate: Bearer error="insufficient_scope"`, as an MCP request is refused.
- `api-docs` serves the OpenAPI document and Swagger UI without a key.
- `api-cors` answers browser preflights for allowed origins only.

## How to get to it (user POV)

- `GET /api/v1/me` with `Authorization: Bearer <key>`.
- `GET /api/v1/openapi` (JSON) and `/api/v1/docs` (browser).

## Driving it with scripts/ui

Preconditions:

- Baseline state. Only the docs page uses the browser; the rest is `curl` against `BASE_URL`.
- A read-and-write API key for the seed user's `acme-corp` membership, in `$PK`. This recipe makes the key outside the UI, the one precondition made that way; making one on screen is [API keys](./api-keys.md). Say in `run.md` how the key was made, and keep it out of the evidence. With `DB` from `<run folder>/instance.env`, run from `app/`:

  ```bash
  PK=$(DATABASE_URL="ecto://postgres:postgres@localhost/$DB" mix run --no-start -e 'Application.ensure_all_started(:goodbase); u = GoodBase.Accounts.get_user_by_email("user@example.com"); a = GoodBase.Accounts.get_account_by_slug("acme-corp"); au = GoodBase.Accounts.get_account_user(u, a); {:ok, {_key, token}} = GoodBase.Accounts.create_api_key(au, %{name: "verify", scopes: ["api:read", "api:write"]}); IO.puts("TOKEN=" <> token)' | sed -n 's/^TOKEN=//p')
  ```

  `$PK` starts with `sk_`.

- **Identity.** `curl -s -H "Authorization: Bearer $PK" $BASE_URL/api/v1/me` answers 200 with `data.user.email` `user@example.com`, `data.account.slug` `acme-corp`, `data.owner` `true`, `data.api_key.name` `verify` with `scopes` `["api:read","api:write"]`, and the permission names in `data.permissions`.
- **Refusals.** The same call with no header, and with `Bearer sk_nope`, answers 401 and `{"errors":{"detail":"Unauthorized - valid API key required"}}`.
- **Scope.** Make a second key with `scopes: ["api:write"]` the same way, in `$WK`. `curl -s -D - -H "Authorization: Bearer $WK" $BASE_URL/api/v1/me` answers 403 with `www-authenticate: Bearer error="insufficient_scope", scope="api:read"`: `/me` needs `api:read`, and write does not imply read.
- **Use is recorded.** `psql ... -Atc "select name, last_used_at is not null from api_keys" "$DB"` prints `verify|t` after the identity call.
- **Spec.** `curl -s $BASE_URL/api/v1/openapi` is OpenAPI `3.0.0` with path `/api/v1/me` and schemas `MeResponse` and `ErrorResponse`. The `/api/v1/me` `get` operation has `"x-access": {"scope": "api:read"}`.
- **Docs page.** `$S/ui goto /api/v1/docs`, then `$S/ui wait '.opblock-summary-path'`; `$S/ui text '.opblock-summary-path'` prints `/api/v1/me`.
- **Preflight.** `curl -s -o /dev/null -D - -X OPTIONS -H "Origin: http://localhost:3000" -H "Access-Control-Request-Method: GET" $BASE_URL/api/v1/me` answers 204 with `access-control-allow-origin: http://localhost:3000`. With `Origin: http://evil.test` there is no such header.
- **Proof.** Save each status and body as `.txt` files in `api/`, and snapshot and screenshot the docs page.

## Gotchas

- `--no-start` keeps `mix run` from starting a second web server; the expression starts only the core app.
- Swagger UI loads its script and styles from a public CDN, so the docs page needs network access.
- Dev allows the origins `http://localhost:3000` and `http://localhost:4321`.
