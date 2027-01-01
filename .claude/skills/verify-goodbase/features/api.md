---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/api_router.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/api_spec.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/api_cors.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/api_access.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/bearer_token.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/controllers/api/**"
---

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

- Baseline state on a fresh `launch`, signed out: `$S/ui reset` prints `signed out: cookies cleared`. The consent step and the docs page use the browser; the rest is `curl`.
- Load `BASE_URL` and `DB` as the [README](./README.md#baseline-preconditions) says, then run `export BASE_URL API=$BASE_URL/api/v1 CB=8976` (any free port). Keep tokens, codes and keys in shell variables.
- Start the redirect listener: `$S/callback $CB 1 > /dev/null &`.

- **OAuth token.** A person's client signs in with the API as the resource.
  1. Register a client: `CID=$(curl -s -X POST -H 'content-type: application/json' -d "{\"client_name\":\"Verify Script\",\"redirect_uris\":[\"http://127.0.0.1:$CB/callback\"],\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"],\"token_endpoint_auth_method\":\"none\"}" $BASE_URL/oauth/register | jq -r .client_id)`.
  2. Make a PKCE pair: `VER=$(python3 -c 'import secrets; print(secrets.token_urlsafe(48))')` and `CH=$(printf %s "$VER" | openssl dgst -sha256 -binary | basenc --base64url | tr -d '=')`.
  3. Run `$S/ui goto "/oauth/authorize?response_type=code&client_id=$CID&redirect_uri=http%3A%2F%2F127.0.0.1%3A$CB%2Fcallback&scope=api%3Aread%20api%3Awrite&state=xyz123&code_challenge=$CH&code_challenge_method=S256&resource=$(jq -rn --arg v "$API" '$v|@uri')"`, which prints a URL ending in `/users/log-in`. Run `$S/ui fill '#login_form_password input[name="user[email]"]' user@example.com`, `$S/ui fill '#login_form_password input[name="user[password]"]' password1234password1234` and `$S/ui click 'role=button[name="Log in only this time"]'`, which prints a URL ending in `/oauth/consent`.
  4. `$S/ui text '#oauth-consent-title'` prints `Allow Verify Script to access your GoodBase account via the API?` and `$S/ui text '#oauth-consent-permissions'` contains `api:read` and `api:write`. Run `$S/ui wait '[data-phx-main].phx-connected #oauth-consent-allow'`, `$S/ui click '#oauth-consent-allow'`, `$S/ui wait 'text=callback received'` and at once `CODE=$($S/ui url | sed -E 's/.*code=([^&]+).*/\1/')`.
  5. `AT=$(curl -s -X POST $BASE_URL/oauth/token --data-urlencode grant_type=authorization_code --data-urlencode "code=$CODE" --data-urlencode "code_verifier=$VER" --data-urlencode "client_id=$CID" --data-urlencode redirect_uri=http://127.0.0.1:$CB/callback --data-urlencode "resource=$API" | jq -r .access_token)`. `echo "${#AT}"` prints a number above 0.
- **Headers for a person.** Run `H=(-H "Authorization: Bearer $AT" -H 'X-Goodbase-Account: acme-corp' -H 'content-type: application/json')`.
- **Identity of a person.** `curl -s -o /dev/null -w '%{http_code}\n' "${H[@]}" $API/me` prints `200`, and `curl -s "${H[@]}" $API/me | jq -c '[.data.principal_kind, .data.user.email, .data.account.slug, .data.owner, .data.credential.kind, (.data.credential.grant_id != null), (.data.permissions | length > 0)]'` prints `["user","user@example.com","acme-corp",true,"human_oauth",true,true]`.
- **Account header.** `curl -s -w ' %{http_code}\n' -H "Authorization: Bearer $AT" $API/me` prints `{"errors":{"detail":"Missing X-Goodbase-Account header"}} 400`. The same with `-H 'X-Goodbase-Account: no-such'` added prints `{"errors":{"detail":"Account not found"}} 404`. `curl -s -H "Authorization: Bearer $AT" $API/accounts | jq -c '[.data[].slug] | sort'` prints `["acme-corp","globex-industries"]`.
- **Service account.** Run `SA=$(curl -s -X POST "${H[@]}" -d '{"name":"API check","purpose":"Verify"}' $API/service-accounts | jq -r .data.id)`. `curl -s "${H[@]}" -X PUT -d '{"permissions":["files:view"],"lock_version":1,"reason":"Reads files"}' $API/service-accounts/$SA/permissions | jq -c .data.external_effective_permissions` prints `["files:view"]`. The same call again with `-o /dev/null -w '%{http_code}\n'` in place of the `jq` pipe prints `409`, because `lock_version` is now 2.
- **Service account keys.** Define `mk(){ curl -s -X POST "${H[@]}" -d "{\"name\":\"$1\",\"scopes\":[\"$2\"],\"expires_at\":\"$(date -u -d '+30 days' +%Y-%m-%dT%H:%M:%SZ)\"}" $API/service-accounts/$SA/credentials | jq -r .data.token; }`. Run `PK=$(mk verify api:read)` and `WK=$(mk write-only api:write)`. `echo "${PK:0:6} ${WK:0:6}"` prints `sk_sa_ sk_sa_`.
- **Identity of a service account.** `curl -s -H "Authorization: Bearer $PK" $API/me | jq -c '[.data.principal_kind, .data.user, .data.service_account.name, .data.credential.kind, .data.permissions]'` prints `["service_account",null,"API check","api_key",["files:view"]]`. `curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $PK" -H 'X-Goodbase-Account: acme-corp' $API/me` prints `400`.
- **People only.** `curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $PK" $API/service-accounts` and the same for `$API/me/notification-digest` each print `403`.
- **Refusals.** `curl -s -w ' %{http_code}\n' $API/me` and `curl -s -w ' %{http_code}\n' -H 'Authorization: Bearer sk_sa_nope' $API/me` each print `{"errors":{"detail":"Unauthorized - valid credential required"}} 401`.
- **Scope.** `curl -s -D - -o /dev/null -H "Authorization: Bearer $WK" $API/me | grep -i -E '^HTTP|www-authenticate'` prints `HTTP/1.1 403 Forbidden` and `www-authenticate: Bearer error="insufficient_scope", scope="api:read"`: `/me` needs `api:read`, and write does not imply read.
- **Use is recorded.** `$S/sql "select last_used_at is not null from service_account_credentials where name = 'verify'"` prints `t`.
- **MCP with a key.** Run `MK=$(mk mcp mcp:read)`, `M=$BASE_URL/accounts/acme-corp/mcp` and `INIT=$(curl -s -D - -X POST -H "authorization: Bearer $MK" -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"0"}}}' $M)`. `echo "$INIT" | head -1` prints `HTTP/1.1 200 OK`. Run `SID=$(echo "$INIT" | sed -n 's/^mcp-session-id: //Ip' | tr -d '\r')`. `curl -s -X POST -H "authorization: Bearer $MK" -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' -H "mcp-session-id: $SID" -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"whoami","arguments":{}}}' $M | jq -c '.result.structuredContent | [.principal_kind, .email]'` prints `["service_account",null]`.
- **Spec.** `curl -s $API/openapi | jq -c '[.openapi, (.paths | has("/api/v1/me")), (.components.schemas | has("MeResponse") and has("ErrorResponse")), .paths["/api/v1/me"].get["x-access"]]'` prints `["3.0.0",true,true,{"scope":"api:read","service_account":true}]`.
- **Docs page.** Run `$S/ui goto /api/v1/docs`, which prints `status 200`, then `$S/ui wait '.opblock-summary-path >> nth=0'`, which exits 0. `$S/ui count '.opblock-summary-path'` prints a number above 1.
- **Preflight.** `curl -s -o /dev/null -D - -X OPTIONS -H 'Origin: http://localhost:3000' -H 'Access-Control-Request-Method: GET' $API/me | grep -i -E '^HTTP|access-control-allow-origin'` prints `HTTP/1.1 204 No Content` and `access-control-allow-origin: http://localhost:3000`. With `Origin: http://evil.test`, the same pipe with `grep -ic access-control-allow-origin` in place of the last `grep` prints `0`.
- **Proof.** Save each status and `jq` line above with ` >> "$RUN_DIR/api/01-results.txt"` appended; none holds a token or key. After **Docs page**, run `$S/ui snapshot api/02-docs.aria.txt` and `$S/ui screenshot api/02-docs.png`.

## Gotchas

- The answer to a create-key call holds the key. Pipe it straight into `jq` and never save the body.
- After the login redirect the consent page may not be connected yet, and a click on it is then lost. Keep both `wait` steps around **Allow**.
- A code lasts 59 seconds and works once. Exchange it right after the redirect.
- An OAuth token for an MCP address does not work on `/api/v1`, and the reverse.
- Swagger UI loads its script and styles from a public CDN, so the docs page needs network access.
- Dev allows the origins `http://localhost:3000` and `http://localhost:4321`.
