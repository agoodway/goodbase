---
name: gb-dev-oauth-setup
disable-model-invocation: true
description: Sets up local Goodbase OAuth and PKCE for the web SPA, SwiftUI starter and MCP. Use for first sign-in, client registration, invalid_client, invalid_scope, CORS, worktree port, issuer mismatch or callback problems in development.
---

# Setup Dev OAuth

For iOS follow [native OAuth provisioning](../../../docs/auth/ios-oauth.md) and the [SwiftUI quick start](https://github.com/agoodway/goodbase-ios). Compare the issuer with `SERVER_ORIGIN`, including the port. Register the bundle ID callback under `native_clients`, never as a SPA redirect or CORS origin. Verify the browser returns to the app and loads accounts. The workflow below covers browser SPAs and MCP.

Follow Goodbase's ownership boundary from `AGENTS.md`: never hardcode product-specific OAuth clients or CORS origins into upstream `app/config/config.exs` or `app/config/dev.exs`; put custom overrides in `app/config/user_app.exs` or the web checkout’s `.env`.

## Workflow

### 1. Inspect the current environment

Run from the repository root to discover the worktree's Phoenix port, running services, and currently provisioned OAuth rows:

```bash
port=$(bash app/scripts/dev_port.sh)
echo "Worktree Phoenix port: ${port}"
ss -tlnp 2>/dev/null | grep -E ":(3000|${port})\b" || true
```

Check what is currently in the dev database:

```bash
cd app && mix run -e '
  clients = GoodBase.Repo.all(Boruta.Ecto.Client) |> Enum.map(&{&1.id, &1.name, &1.redirect_uris, &1.metadata})
  scopes = GoodBase.Repo.all(Boruta.Ecto.Scope) |> Enum.map(& &1.name) |> Enum.sort()
  IO.inspect(clients, label: "oauth_clients")
  IO.inspect(scopes, label: "oauth_scopes")
'
```

Expected defaults for local development:
- **Scopes**: `["api:read", "api:write"]` (plus `["mcp:read", "mcp:write"]` when `GoodBase.MCP` is enabled).
- **Dev SPA client**:
  - `id`: `22222222-2222-4222-8222-222222222222`
  - `name`: `"GoodBase Web (dev)"`
  - `redirect_uris`: `["http://localhost:3000/auth/callback"]`
  - `metadata`: `%{"identity_basis" => "preregistered", "role" => "spa", "skip_consent" => false}`
- **Dev MCP loopback client** (when MCP is enabled): `11111111-1111-4111-8111-111111111111` (`http://127.0.0.1/callback`).

### 2. Provision OAuth scopes, clients, and dev seeds

If the database has not been created or migrated yet, run `just setup` from the repo root.

If the database already exists but is missing `api:read`, `api:write`, or the dev SPA client (`22222222-2222-4222-8222-222222222222`), run the idempotent seed script (preserves existing users and accounts):

```bash
cd app && mix run apps/goodbase/priv/repo/seeds.exs
```

To provision **only** OAuth scopes and clients without creating the seeded user (`user@example.com` / `password1234password1234`), run:

```bash
cd app && mix run -e ':ok = GoodBase.Oauth.Provisioning.provision()'
```

### 3. Configure custom dev SPA clients or ports (only if needed)

Skip this step if you are using the default `goodbase-web` starter at `http://localhost:3000`.

If the user needs a different origin/port, multiple redirect URIs, a custom client ID, or `skip_consent: true` in dev:

1. Add the client and origin in `app/config/user_app.exs` (create it if missing; upstream never edits it):

   ```elixir
   import Config

   if config_env() == :dev do
     config :goodbase_web, :cors_origins, [
       "http://localhost:3000",
       "http://localhost:4321",
       "http://localhost:5173"
     ]

     config :goodbase, GoodBase.Oauth,
       spa_clients: [
         %{
           id: "33333333-3333-4333-8333-333333333333",
           name: "Custom Local SPA",
           redirect_uris: ["http://localhost:5173/auth/callback"],
           skip_consent: false
         }
       ]
   end
   ```

2. Re-run provisioning:

   ```bash
   cd app && mix run -e ':ok = GoodBase.Oauth.Provisioning.provision()'
   ```

3. Set matching env vars in the web checkout’s `.env` (copy from `.env.example`):

   ```dotenv
   VITE_GOODBASE_URL=http://localhost:<port>
   VITE_OAUTH_CLIENT_ID=33333333-3333-4333-8333-333333333333
   VITE_OAUTH_SCOPES=api:read api:write
   ```

   Set `VITE_GOODBASE_URL` to the actual Phoenix origin in the web checkout before starting Vite.

### 4. Verify metadata, CORS, and authorize redirect

With Phoenix running (`just up`), verify the live OAuth endpoints on the worktree port:

```bash
port=$(bash app/scripts/dev_port.sh)

# 1. RFC 9728 Protected Resource Metadata for /api/v1
curl -fsS "http://localhost:${port}/.well-known/oauth-protected-resource/api/v1"

# 2. RFC 8414 Authorization Server Metadata
curl -fsS "http://localhost:${port}/.well-known/oauth-authorization-server"

# 3. CORS preflight for the SPA origin
curl -fsS -I -X OPTIONS \
  -H "Origin: http://localhost:3000" \
  -H "Access-Control-Request-Method: POST" \
  -H "Access-Control-Request-Headers: authorization, content-type, x-goodbase-account" \
  "http://localhost:${port}/oauth/token"
```

Confirm:
- `/.well-known/oauth-protected-resource/api/v1` returns `"resource":"http://localhost:<port>/api/v1"` and `"scopes_supported":["api:read","api:write"]`.
- `OPTIONS /oauth/token` returns `access-control-allow-origin: http://localhost:3000`.
- Re-checking `Boruta.Ecto.Client` shows the expected SPA client ID and `redirect_uris`.

### 5. Hand off run commands to the user

Once verified, tell the user:
- Start Phoenix (if not already running): `just up` (port `<port>`).
- In the web checkout run `just setup` once, then `just dev` (`http://localhost:3000`).
- Open `http://localhost:3000`, click **Sign in with GoodBase**, sign in with the seeded dev account (`user@example.com` / `password1234password1234`), and approve consent.

## Gotchas

- **Stale dev DB missing SPA client / `api:*` scopes**: Existing databases seeded before `/api/v1` OAuth was added only contain `mcp:read`, `mcp:write`, and the MCP client `11111111-...`. Always re-run `mix run apps/goodbase/priv/repo/seeds.exs` or `GoodBase.Oauth.Provisioning.provision()`.
- **Login button stuck on `Redirecting...`**: `goodbase-web` navigates via `window.location.assign("<VITE_GOODBASE_URL>/oauth/authorize?...")`. Check that Phoenix is running and reachable from the user's browser at `VITE_GOODBASE_URL` (if browsing from another machine, `localhost:<port>` will not resolve — set `VITE_GOODBASE_URL` to the reachable host and add the SPA's origin to `:cors_origins` and `redirect_uris`).
- **`Issuer mismatch` on `/auth/callback`**: `goodbase-web` validates RFC 9207 `iss` against `VITE_GOODBASE_URL`. Ensure the host and port match Phoenix's `Endpoint.url()` exactly (avoid mixing `127.0.0.1` with `localhost`, or a stale port from another worktree).
- **Updating an existing SPA client's `redirect_uris`**: `GoodBase.Oauth.Provisioning` refuses to silently overwrite an existing client whose config differs. Either pick a fresh UUID or delete the old dev row from `oauth_clients` before re-running `provision/0`.
- **WebSocket handshake rejected on `/api/v1/socket`**: `GoodBaseWeb.ApiSocket` enforces `GoodBaseWeb.ApiCors.check_origin?/1`, which uses the same `:cors_origins` allowlist as HTTP CORS. Ensure the SPA origin is listed there and restart Phoenix after changing config.
- **MCP vs API channel isolation**: Tokens issued for `resource=<issuer>/mcp` cannot access `/api/v1/*`, and tokens issued for `resource=<issuer>/api/v1` cannot access `/accounts/:slug/mcp`.
