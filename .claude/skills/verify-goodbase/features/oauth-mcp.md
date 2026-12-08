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

- Baseline state, signed out (`$S/ui reset`). No consent is stored: `select count(*) from oauth_consents` prints `0`.
- `BASE_URL` and `DB` come from `<run folder>/instance.env`. Set `MCP=$BASE_URL/accounts/acme-corp/mcp` and `CB=8976` (any free port).
- Start the redirect listener for the three redirects below: `$S/callback $CB 3 > /dev/null &`.

- **No token.** `curl -s -D - -X POST -H 'content-type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' $MCP` answers 401. The `www-authenticate` header holds `resource_metadata="BASE_URL/.well-known/oauth-protected-resource/accounts/acme-corp/mcp"`.
- **Metadata.** `curl -s $BASE_URL/.well-known/oauth-protected-resource/accounts/acme-corp/mcp` names `resource` `$MCP`, `authorization_servers` `[BASE_URL]` and scopes `mcp:read` and `mcp:write`. `curl -s $BASE_URL/.well-known/oauth-authorization-server` names the `/oauth/authorize`, `/oauth/token`, `/oauth/register` and `/oauth/revoke` endpoints and `code_challenge_methods_supported` `["S256"]`.
- **Register.** `curl -s -X POST -H 'content-type: application/json' -d "{\"client_name\":\"Verify Script\",\"redirect_uris\":[\"http://127.0.0.1:$CB/callback\"],\"grant_types\":[\"authorization_code\",\"refresh_token\"],\"response_types\":[\"code\"],\"token_endpoint_auth_method\":\"none\"}" $BASE_URL/oauth/register` answers 201 with a `client_id`. Keep it in `CID`.
- **Build the authorize address.** Make a PKCE pair: `VER=$(python3 -c 'import secrets; print(secrets.token_urlsafe(48))')` and `CH=$(printf %s "$VER" | openssl dgst -sha256 -binary | basenc --base64url | tr -d '=')`. Then `AUTH="/oauth/authorize?response_type=code&client_id=$CID&redirect_uri=http%3A%2F%2F127.0.0.1%3A$CB%2Fcallback&scope=mcp%3Aread%20mcp%3Awrite&state=xyz123&code_challenge=$CH&code_challenge_method=S256&resource=<$MCP, percent-encoded>"`.
- **Signed out.** Run `$S/ui goto "$AUTH"`. The URL ends in `/users/log-in` and `$S/ui text 'role=alert'` prints `You must log in to access this page.` Sign in with the password form ([log in](./log-in.md)). The URL becomes `/oauth/consent`.
- **Consent screen.** `$S/ui text '#oauth-consent-title'` prints `Allow Verify Script to access Acme Corp?` and `$S/ui text '#oauth-consent-identity'` prints `Signed in as user@example.com`. `#oauth-consent-permissions` lists `mcp:read` and `mcp:write`. `#oauth-consent-details` shows account `Acme Corp`, the MCP destination `$MCP` and `Sends you back to 127.0.0.1:8976`. `#oauth-consent-loopback-warning` is present. The buttons are `#oauth-consent-deny` (`Deny`) and `#oauth-consent-allow` (`Allow access`).
- **Deny.** Run `$S/ui click '#oauth-consent-deny'`. The URL is `http://127.0.0.1:8976/callback?error=access_denied&state=xyz123`, and `select count(*) from oauth_consents` prints `0`.
- **Allow.** Run `$S/ui goto "$AUTH"` (the consent screen again), then `$S/ui click '#oauth-consent-allow'`. The URL is `http://127.0.0.1:8976/callback?code=<code>&expires_in=59&state=xyz123`. Take the code at once: `CODE=$($S/ui url | sed -E 's/.*code=([^&]+).*/\1/')`.
- **Token.** `curl -s -X POST $BASE_URL/oauth/token --data-urlencode grant_type=authorization_code --data-urlencode "code=$CODE" --data-urlencode "code_verifier=$VER" --data-urlencode "client_id=$CID" --data-urlencode redirect_uri=http://127.0.0.1:$CB/callback --data-urlencode "resource=$MCP"` answers with `token_type` `bearer`, `scope` `mcp:read mcp:write`, an `access_token` (keep it in `AT`) and a `refresh_token` (`RT`).
- **Initialize.** POST `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"0"}}}` to `$MCP` with `-D -` and the headers `authorization: Bearer $AT`, `content-type: application/json` and `accept: application/json, text/event-stream`. It answers 200 with `serverInfo.name` `goodbase`, and a `mcp-session-id` response header. Keep that in `SID` and send `mcp-session-id: $SID` on the calls below.
- **Tools.** `{"jsonrpc":"2.0","id":2,"method":"tools/list"}` lists one tool, `whoami`. `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"whoami","arguments":{}}}` answers with `structuredContent` holding `email` `user@example.com`, account `Acme Corp` / `acme-corp`, and the token's `scopes`.
- **Refused calls.** With the same token: `tools/call` of `nope` answers JSON-RPC error `-32602` `Unknown tool: nope`; `resources/list` answers `-32601` `Method not found: resources/list`; the `tools/list` call sent with `content-type: text/plain` answers 415; sent to `$BASE_URL/accounts/globex-industries/mcp` it answers 401 `invalid_token`, although the user owns that account too; sent to `$BASE_URL/accounts/no-such/mcp` it answers 404.
- **Stored consent.** `psql ... -Atc "select client_id, resource, scopes from oauth_consents" "$DB"` prints one row: `$CID`, `$MCP` and `{mcp:read,mcp:write}`.
- **Consent is remembered.** Run `$S/ui goto "$AUTH"` again. It goes straight to `http://127.0.0.1:8976/callback?code=...` without the consent screen.
- **Refresh.** `curl -s -X POST $BASE_URL/oauth/token --data-urlencode grant_type=refresh_token --data-urlencode "refresh_token=$RT" --data-urlencode "client_id=$CID" --data-urlencode "resource=$MCP"` answers with a new `access_token` and `refresh_token`.
- **Revoke.** `curl -s -o /dev/null -w '%{http_code}' -X POST $BASE_URL/oauth/revoke --data-urlencode "token=<the new access token>" --data-urlencode "client_id=$CID"` prints `200`. A call to `$MCP` with that token then answers 401 `invalid_token`.
- **Proof.** Snapshot and screenshot the consent screen into `oauth-mcp/`. Save each status and body as `.txt`, after cutting the tokens and the code out, for example with `sed -E 's/("(access_token|refresh_token)":")[^"]*/\1<redacted>/g; s/code=[A-Za-z0-9_-]+/code=<redacted>/g'`.

## Gotchas

- Without the listener nothing answers on `127.0.0.1:$CB`, so the browser shows an error page and `$S/ui url` prints `chrome-error://chromewebdata/` with no code. Each redirect uses up one of the listener's requests; start it with the count the recipe needs, and it exits on its own after the last.
- The code lasts 59 seconds and works once. Exchange it right after the redirect.
- After `initialize`, a call without the `mcp-session-id` header answers 400 `Session ID required`.
- A token is bound to the account in its `resource`. It is refused on every other account, with the same 401 as a bad token.
- An unknown account slug answers 404, not 401, whatever the token.
- Asking again for the same or fewer scopes for a client the user already allowed skips the consent screen. Register a new client to see the screen again.
- `Deny` stores nothing, so the next authorize shows the screen again.
- The consent screen renders inside the stock Phoenix page layout for now, banner and top menu included.
- The upstream server offers one tool, `whoami`. Tools that need a write scope or a role permission come from a user app and are not in a fresh instance.
