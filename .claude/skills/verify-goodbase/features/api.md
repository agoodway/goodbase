# JSON API

Programs call `/api/v1` with a bearer token: a person's OAuth access token, or a service account's API key. The API describes itself as an OpenAPI document with a Swagger UI page.

## Sub-features

- `api-oauth` signs a person in with OAuth and gives their client a token for the API.
- `api-me` tells the caller which person or service account, account, credential and permissions the token stands for.
- `api-account` needs the account's slug in `X-Goodbase-Account` from a person, and refuses that header from a service account.
- `api-auth` refuses a missing, malformed, revoked or expired token with 401.
- `api-access` refuses an action whose scope the token lacks with 403 and `WWW-Authenticate: Bearer error="insufficient_scope"`, as an MCP request is refused.
- `api-service-accounts` lets a person create a service account and its keys over the API, and refuses the same from a service account.
- `api-docs` serves the OpenAPI document and Swagger UI without a token.
- `api-cors` answers browser preflights for allowed origins only.

## How to get to it (user POV)

- `GET /api/v1/me` with `Authorization: Bearer <token>`.
- The client opens `/oauth/authorize?...` in the user's browser to get an OAuth token.
- `/dashboard/accounts/<slug>/service-accounts` for a service account key, or `POST /api/v1/service-accounts` and the routes below it.
- `GET /api/v1/openapi` (JSON) and `/api/v1/docs` (browser).

## Driving it with scripts/ui

Preconditions:

- Baseline state, signed out (`$S/ui reset`). The consent step and the docs page use the browser; the rest is `curl`.
- `BASE_URL` and `DB` come from `<run folder>/instance.env`. Set `API=$BASE_URL/api/v1` and `CB=8976` (any free port). Keep tokens, codes and keys in shell variables.

- **OAuth token.** A person's client signs in as in [OAuth and MCP](./oauth-mcp.md), with the API as the resource:
  1. Start the listener with `$S/callback $CB 1 > /dev/null &`.
  2. Register a client, and make `VER` and `CH`, exactly as in **Register** and **Build the authorize address** there.
  3. `$S/ui goto "/oauth/authorize?response_type=code&client_id=$CID&redirect_uri=http%3A%2F%2F127.0.0.1%3A$CB%2Fcallback&scope=api%3Aread%20api%3Awrite&state=xyz123&code_challenge=$CH&code_challenge_method=S256&resource=$(jq -rn --arg v "$API" '$v|@uri')"`. It ends on `/users/log-in`. Sign in with the password form ([log in](./log-in.md)).
  4. `$S/ui text '#oauth-consent-title'` prints `Allow Verify Script to access your GoodBase account via the API?` and `#oauth-consent-permissions` lists `api:read` and `api:write`. Run `$S/ui wait '[data-phx-main].phx-connected #oauth-consent-allow'`, `$S/ui click '#oauth-consent-allow'`, `$S/ui wait 'text=callback received'` and at once `CODE=$($S/ui url | sed -E 's/.*code=([^&]+).*/\1/')`.
  5. `AT=$(curl -s -X POST $BASE_URL/oauth/token --data-urlencode grant_type=authorization_code --data-urlencode "code=$CODE" --data-urlencode "code_verifier=$VER" --data-urlencode "client_id=$CID" --data-urlencode redirect_uri=http://127.0.0.1:$CB/callback --data-urlencode "resource=$API" | jq -r .access_token)`.
- **Headers for a person.** Set `H=(-H "Authorization: Bearer $AT" -H 'X-Goodbase-Account: acme-corp' -H 'content-type: application/json')`.
- **Identity of a person.** `curl -s "${H[@]}" $API/me` answers 200 with `data.principal_kind` `user`, `data.user.email` `user@example.com`, `data.account.slug` `acme-corp`, `data.owner` `true`, `data.credential.kind` `human_oauth` with a `grant_id`, and the permission names in `data.permissions`.
- **Account header.** `curl -s -H "Authorization: Bearer $AT" $API/me` answers 400 `Missing X-Goodbase-Account header`. With `X-Goodbase-Account: no-such` it answers 404 `Account not found`. `GET $API/accounts` needs no account header and lists both seeded accounts.
- **Service account.** `SA=$(curl -s -X POST "${H[@]}" -d '{"name":"API check","purpose":"Verify"}' $API/service-accounts | jq -r .data.id)`. Then `curl -s -X PUT "${H[@]}" -d '{"permissions":["files:view"],"lock_version":1,"reason":"Reads files"}' $API/service-accounts/$SA/permissions` answers 200 with `external_effective_permissions` `["files:view"]`. The same call again answers 409, because `lock_version` is now 2.
- **Service account keys.** Define `mk(){ curl -s -X POST "${H[@]}" -d "{\"name\":\"$1\",\"scopes\":[\"$2\"],\"expires_at\":\"$(date -u -d '+30 days' +%Y-%m-%dT%H:%M:%SZ)\"}" $API/service-accounts/$SA/credentials | jq -r .data.token; }`. Run `PK=$(mk verify api:read)` and `WK=$(mk write-only api:write)`. Both start with `sk_sa_`.
- **Identity of a service account.** `curl -s -H "Authorization: Bearer $PK" $API/me` answers 200 with `data.principal_kind` `service_account`, `data.user` `null`, `data.service_account.name` `API check`, `data.credential.kind` `api_key` and `data.permissions` `["files:view"]`. The same call with `-H 'X-Goodbase-Account: acme-corp'` answers 400.
- **People only.** With `$PK`, `GET $API/service-accounts` and `GET $API/me/notification-digest` answer 403.
- **Refusals.** `$API/me` with no header, and with `Bearer sk_sa_nope`, answers 401 and `{"errors":{"detail":"Unauthorized - valid credential required"}}`.
- **Scope.** `curl -s -D - -H "Authorization: Bearer $WK" $API/me` answers 403 with `www-authenticate: Bearer error="insufficient_scope", scope="api:read"`: `/me` needs `api:read`, and write does not imply read.
- **Use is recorded.** `psql ... -Atc "select last_used_at is not null from service_account_credentials where name = 'verify'" "$DB"` prints `t` after the identity call.
- **MCP with a key.** Make `MK=$(mk mcp mcp:read)`. `initialize` and then `whoami` on `$BASE_URL/accounts/acme-corp/mcp`, as in [OAuth and MCP](./oauth-mcp.md), answer with `principal_kind` `service_account` and `email` `null`.
- **Spec.** `curl -s $API/openapi` is OpenAPI `3.0.0` with path `/api/v1/me` and schemas `MeResponse` and `ErrorResponse`. The `/api/v1/me` `get` operation has `"x-access": {"scope": "api:read", "service_account": true}`.
- **Docs page.** `$S/ui goto /api/v1/docs`, then `$S/ui wait '.opblock-summary-path >> nth=0'`. `$S/ui count '.opblock-summary-path'` prints more than 1.
- **Preflight.** `curl -s -o /dev/null -D - -X OPTIONS -H "Origin: http://localhost:3000" -H "Access-Control-Request-Method: GET" $API/me` answers 204 with `access-control-allow-origin: http://localhost:3000`. With `Origin: http://evil.test` there is no such header.
- **Proof.** Save each status and body as `.txt` files in `api/`, with tokens and keys cut out, and snapshot and screenshot the docs page.

## Gotchas

- The answer to a create-key call holds the key. Pipe it straight into `jq` and never save the body.
- After the login redirect the consent page may not be connected yet, and a click on it is then lost. Keep both `wait` steps around **Allow**.
- A code lasts 59 seconds and works once. Exchange it right after the redirect.
- An OAuth token for an MCP address does not work on `/api/v1`, and the reverse.
- Swagger UI loads its script and styles from a public CDN, so the docs page needs network access.
- Dev allows the origins `http://localhost:3000` and `http://localhost:4321`.
