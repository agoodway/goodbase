---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/controllers/oauth/**"
  - "app/apps/goodbase_web/lib/goodbase_web/live/oauth/**"
  - "app/apps/goodbase_web/lib/goodbase_web/mcp/**"
  - "app/apps/goodbase/lib/goodbase/oauth.ex"
  - "app/apps/goodbase/lib/goodbase/oauth/**"
  - "app/apps/goodbase/lib/goodbase/mcp.ex"
  - "app/apps/goodbase/lib/goodbase/mcp/**"
---

# OAuth and MCP

An MCP client connects to one account at `/accounts/<account slug>/mcp`. It finds the OAuth server from that address, registers itself, and sends the user to a consent screen in the browser. Once the user allows it, the client holds a token that works for that account only and calls the account's tools with it.

## Sub-features

- `mcp-challenge` refuses a call without a token with 401 and says where the OAuth metadata is.
- `oauth-metadata` describes the protected resource and the authorization server.
- `oauth-register` registers a public client with a loopback redirect address.
- `oauth-consent` shows the signed-in user which client asks for which account and scopes, with `Deny` and `Allow access`.
- `oauth-consent-remembered` skips the screen when the user already allowed that client for that account.
- `oauth-token` exchanges the code for an access token and a refresh token, refreshes, and revokes.
- `mcp-tools` lists the tools and runs `whoami` for the token's user and account.
- `mcp-refusals` refuses another account, an unknown account, a non-JSON body, an unknown tool and methods the server does not offer.

## How to get to it (user POV)

- An MCP client is given the address `BASE_URL/accounts/<account slug>/mcp`.
- The client opens `/oauth/authorize?...` in the user's browser. A signed-out user signs in first and is brought back.
- The client calls `/oauth/register`, `/oauth/token` and `/oauth/revoke` itself.

## Driving it with scripts/ui

Preconditions:

- Baseline state on a fresh `launch`, signed out: `$S/ui reset` prints `signed out: cookies cleared`. No consent is stored: `$S/sql "select count(*) from oauth_consents"` prints `0`.
- Load `BASE_URL` as the [README](./README.md#baseline-preconditions) says. Run `export BASE_URL MCP=$BASE_URL/accounts/acme-corp/mcp CB=8976` (any free port); the `jq` checks read `BASE_URL`, `MCP` and `AT` from the environment.
- Start the redirect listener for the three redirects below: `$S/callback $CB 3 > /dev/null &`.
- Define the MCP call once: `mcp(){ curl -s -D - -X POST -H "authorization: Bearer $AT" -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' ${SID:+-H "mcp-session-id: $SID"} -d "$1" "${2:-$MCP}"; }`. `mcp '<json>'` prints the response headers, a blank line and the body.

- **No token.** `curl -s -D - -X POST -H 'content-type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' $MCP` prints `HTTP/1.1 401` on its first line, and its `www-authenticate` header contains `resource_metadata="BASE_URL/.well-known/oauth-protected-resource/accounts/acme-corp/mcp"`.
- **Metadata.** `curl -s $BASE_URL/.well-known/oauth-protected-resource/accounts/acme-corp/mcp | jq -c '[.resource == env.MCP, .authorization_servers == [env.MCP], .scopes_supported]'` prints `[true,true,["mcp:read","mcp:write"]]`: the resource names its own address as its authorization server. `curl -s $BASE_URL/.well-known/oauth-authorization-server | jq -c '[.authorization_endpoint, .token_endpoint, .registration_endpoint, .revocation_endpoint, .code_challenge_methods_supported] | .[:4] |= map(sub(env.BASE_URL; ""))'` prints `["/oauth/authorize","/oauth/token","/oauth/register","/oauth/revoke",["S256"]]`.
- **Register.** Run `REG=$(curl -s -w '\n%{http_code}' -X POST -H 'content-type: application/json' -d "{\"client_name\":\"Verify Script\",\"redirect_uris\":[\"http://127.0.0.1:$CB/callback\"],\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"],\"token_endpoint_auth_method\":\"none\"}" $BASE_URL/oauth/register)`. `echo "$REG" | tail -1` prints `201`. Run `CID=$(echo "$REG" | head -1 | jq -r .client_id)`.
- **Build the authorize address.** Run `VER=$(python3 -c 'import secrets; print(secrets.token_urlsafe(48))')`, `CH=$(printf %s "$VER" | openssl dgst -sha256 -binary | basenc --base64url | tr -d '=')` and `AUTH="/oauth/authorize?response_type=code&client_id=$CID&redirect_uri=http%3A%2F%2F127.0.0.1%3A$CB%2Fcallback&scope=mcp%3Aread%20mcp%3Awrite&state=xyz123&code_challenge=$CH&code_challenge_method=S256&resource=$(jq -rn --arg v "$MCP" '$v|@uri')"`.
- **Signed out.** Run `$S/ui goto "$AUTH"`. It prints a URL ending in `/users/log-in`, and `$S/ui text '#flash-error'` prints `You must log in to access this page.` Run `$S/ui fill '#login_form_password input[name="user[email]"]' user@example.com`, `$S/ui fill '#login_form_password input[name="user[password]"]' password1234password1234` and `$S/ui click 'role=button[name="Log in only this time"]'`, which prints a URL containing `/oauth/consent`.
- **Consent screen.** `$S/ui text '#oauth-consent-title'` prints `Allow Verify Script to access Acme Corp?` and `$S/ui text '#oauth-consent-identity'` prints `Signed in as user@example.com`. `$S/ui text '#oauth-consent-permissions'` contains `mcp:read` and `mcp:write`. `$S/ui text '#oauth-consent-details'` contains `Acme Corp`, `$MCP`, `Sends you back to` and `127.0.0.1:8976`. `$S/ui count '#oauth-consent-loopback-warning'` prints `1`, `$S/ui text '#oauth-consent-deny'` prints `Deny` and `$S/ui text '#oauth-consent-allow'` prints `Allow access`.
- **Deny.** Run `$S/ui wait '[data-phx-main].phx-connected #oauth-consent-deny'` and `$S/ui click '#oauth-consent-deny'`. `$S/ui url` starts with `http://127.0.0.1:8976/callback?` and contains `error=access_denied`, `state=xyz123` and `iss=`, and `$S/sql "select count(*) from oauth_consents"` prints `0`.
- **Allow.** Run `$S/ui goto "$AUTH"`, `$S/ui wait '[data-phx-main].phx-connected #oauth-consent-allow'` and `$S/ui click '#oauth-consent-allow'`. `$S/ui url` starts with `http://127.0.0.1:8976/callback?code=` and contains `&expires_in=59&state=xyz123`. Take the code at once: `CODE=$($S/ui url | sed -E 's/.*code=([^&]+).*/\1/')`.
- **Token.** Run `TOK=$(curl -s -X POST $BASE_URL/oauth/token --data-urlencode grant_type=authorization_code --data-urlencode "code=$CODE" --data-urlencode "code_verifier=$VER" --data-urlencode "client_id=$CID" --data-urlencode redirect_uri=http://127.0.0.1:$CB/callback --data-urlencode "resource=$MCP")`. `echo "$TOK" | jq -c '[.token_type, .scope, (.access_token | length > 0), (.refresh_token | length > 0)]'` prints `["bearer","mcp:read mcp:write",true,true]`. Run `export AT=$(echo "$TOK" | jq -r .access_token)` and `RT=$(echo "$TOK" | jq -r .refresh_token)`.
- **Initialize.** Run `INIT=$(mcp '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"0"}}}')`. `echo "$INIT" | head -1` prints `HTTP/1.1 200 OK`, and `echo "$INIT" | tail -1 | jq -r .result.serverInfo.name` prints `goodbase`. Run `SID=$(echo "$INIT" | sed -n 's/^mcp-session-id: //Ip' | tr -d '\r')`; `echo "${#SID}"` prints a number above 0.
- **Tools.** `mcp '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | tail -1 | jq -c '[.result.tools[].name]'` prints `["list_visible_expirations","read_effective_profile","read_usage","read_usage_history","whoami"]`. `mcp '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"whoami","arguments":{}}}' | tail -1 | jq -c '.result.structuredContent | [.email, .account.name, .account.slug, .scopes]'` prints `["user@example.com","Acme Corp","acme-corp",["mcp:read","mcp:write"]]`.
- **Refused calls.** With the same token: `mcp '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"nope","arguments":{}}}' | tail -1 | jq -c '[.error.code, .error.message]'` prints `[-32602,"Unknown tool: nope"]`. `mcp '{"jsonrpc":"2.0","id":5,"method":"resources/list"}' | tail -1 | jq -c '[.error.code, .error.message]'` prints `[-32601,"Method not found: resources/list"]`. `curl -s -o /dev/null -w '%{http_code}\n' -X POST -H "authorization: Bearer $AT" -H 'content-type: text/plain' -H "mcp-session-id: $SID" -d '{"jsonrpc":"2.0","id":6,"method":"tools/list"}' $MCP` prints `415`. `mcp '{"jsonrpc":"2.0","id":7,"method":"tools/list"}' $BASE_URL/accounts/globex-industries/mcp | head -1` prints `HTTP/1.1 401 Unauthorized` and the response contains `invalid_token`, although the user owns that account too. `mcp '{"jsonrpc":"2.0","id":8,"method":"tools/list"}' $BASE_URL/accounts/no-such/mcp | head -1` prints `HTTP/1.1 404 Not Found`.
- **Stored consent.** `$S/sql "select client_id = '$CID', resource = '$MCP', scopes from oauth_consents"` prints `t|t|{mcp:read,mcp:write}`.
- **Consent is remembered.** Run `$S/ui goto "$AUTH"`. `$S/ui url` starts with `http://127.0.0.1:8976/callback?code=`, with no consent screen in between.
- **Refresh.** Run `NEW=$(curl -s -X POST $BASE_URL/oauth/token --data-urlencode grant_type=refresh_token --data-urlencode "refresh_token=$RT" --data-urlencode "client_id=$CID" --data-urlencode "resource=$MCP")`. `echo "$NEW" | jq -c '[(.access_token | length > 0), (.refresh_token | length > 0), .access_token != env.AT]'` prints `[true,true,true]`. Run `AT2=$(echo "$NEW" | jq -r .access_token)`.
- **Revoke.** `curl -s -o /dev/null -w '%{http_code}\n' -X POST $BASE_URL/oauth/revoke --data-urlencode "token=$AT2" --data-urlencode "client_id=$CID"` prints `200`. Then `AT=$AT2 SID= mcp '{"jsonrpc":"2.0","id":9,"method":"tools/list"}' | head -1` prints `HTTP/1.1 401 Unauthorized`.
- **Proof.** During **Consent screen**, run `$S/ui snapshot oauth-mcp/01-consent.aria.txt` and `$S/ui screenshot oauth-mcp/01-consent.png`. Save each `jq` line above with ` >> "$RUN_DIR/oauth-mcp/02-results.txt"` appended; they hold no token or code.

## Gotchas

- Without the listener nothing answers on `127.0.0.1:$CB`, so the browser shows an error page and `$S/ui url` prints `chrome-error://chromewebdata/` with no code. Each redirect uses up one of the listener's requests; start it with the count the recipe needs, and it exits on its own after the last.
- The code lasts 59 seconds and works once. Exchange it right after the redirect.
- After `initialize`, a call without the `mcp-session-id` header answers 400 `Session ID required`.
- A token is bound to the account in its `resource`. It is refused on every other account, with the same 401 as a bad token.
- An unknown account slug answers 404, not 401, whatever the token.
- Asking again for the same or fewer scopes for a client the user already allowed skips the consent screen. Register a new client to see the screen again.
- `Deny` stores nothing, so the next authorize shows the screen again.
- The consent screen renders in `Layouts.app`, under the site-wide top bar.
- A fresh instance offers five read tools, among them `whoami`. Tools that need a write scope come from a user app and are not in a fresh instance.
