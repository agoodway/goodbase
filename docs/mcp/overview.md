# OAuth and MCP

Goodbase ships an OAuth 2.1 authorization server and one MCP endpoint per
account at `/accounts/<slug>/mcp`. Clients such as Claude, Cursor, and MCP
Inspector connect with OAuth using PKCE, refresh tokens, dynamic client
registration, or client ID metadata documents. Each token is bound to one user
and one account's MCP URL. It does not work against another account's endpoint,
and the endpoint rejects browser session cookies.

For new ChatGPT connections,
[allow the ChatGPT callbacks](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/oauth.md)
before upgrading. Existing grants continue to work without this change.

Each account has its own authorization server whose issuer is the account's MCP
URL. Goodbase serves its authorization-server metadata at
`/.well-known/oauth-authorization-server/accounts/<slug>/mcp` and
`/accounts/<slug>/mcp/.well-known/oauth-authorization-server`. It serves the
endpoint's protected-resource metadata at
`/.well-known/oauth-protected-resource/accounts/<slug>/mcp` and
`/accounts/<slug>/mcp/.well-known/oauth-protected-resource`. The account's
authorize and token endpoints at `/accounts/<slug>/oauth/authorize` and
`/accounts/<slug>/oauth/token` bind every request to that account, so a client
that omits the RFC 8707 `resource` parameter still receives a token bound to
that account alone. The shared `/oauth/authorize` and `/oauth/token` endpoints
still require `resource`. Authorization responses include the RFC 9207 `iss`
parameter, and the metadata advertises client ID metadata documents.

Software that runs without a person, such as scripts, CI jobs, and
server-to-server agents, can authenticate with a
[service account](../auth/service-accounts.md) API key in the header
`Authorization: Bearer sk_sa_...`. The key needs `mcp:read`, `mcp:write`, or
both, chosen at `/dashboard/accounts/<slug>/service-accounts`, and works only
on its own account's endpoint. A service account can also obtain a short-lived
access token from its
[OAuth client](../auth/service-accounts.md#oauth-clients) using the
`client_credentials` grant for that endpoint. The service account does not need
`mcp:connect` itself, but the account's allowed permissions must include
`mcp:connect`. An account whose allowed permissions exclude `mcp:connect`
answers 404 to both users and service accounts. Each tool then checks the
service account's permissions.

Members with `mcp:connect` find the endpoint URL at
`/dashboard/accounts/<slug>/mcp`, linked from the "MCP" item in the sidebar.
That page shows setup snippets for common clients, the server's tools with
whether the member's roles allow each one, and the OAuth clients connected to
that account. Revoking a client there deletes its remembered consent and
revokes its access and refresh tokens for that account through
`GoodBase.Oauth.Grants`, so its next call fails.

A fresh checkout runs `GoodBase.MCP.DefaultServer`, which exposes `whoami` from
`GoodBase.MCP.Tools.Core` and four read-only account profile tools from
`GoodBase.MCP.Tools.AccountProfiles`: `read_effective_profile`, `read_usage`,
`read_usage_history`, and `list_visible_expirations`. `whoami` returns
`principal_kind`, the user's `email` or the service account's `id` and `name`,
the effective `time_zone`, the account's `name`, `slug`, and `time_zone`, and
the granted `scopes`. Your app adds its own tools without editing
`apps/goodbase` or `apps/goodbase_web`.

Goodbase checks every tool call twice: first for the token or key scope
(`mcp:read` or `mcp:write`, where write does not imply read), and then for the
caller's permissions in that account. A user's permissions come from their
roles, while a service account's permissions are its assigned permissions that
the installation exposes to API keys. A user needs `mcp:connect` to connect at
all, which the Admin and Member roles grant by default. A user who lacks
`mcp:connect` receives a 404, matching an unknown account. A call that the
caller cannot make fails with JSON-RPC error code `-32003` naming the missing
permission. Goodbase reads permissions from the database on every request, so a
role change applies on the next call without a new token. The endpoint refuses
any POST whose content type is not `application/json` or `application/*+json`
with HTTP 415. `tools/list` returns only the tools that the caller can run with
the current token scopes, account permissions, and account profile settings,
and `tools/call` rechecks those rules on every request.

A tool with a `permission:` accepts service accounts by default. Add
`service_account: false` to its `access` rule to restrict it to human users. A
tool with `permission: nil` refuses service accounts with `-32003` unless its
rule sets `service_account: true`:

```elixir
access "list_invoices", scope: :read, permission: "invoices:view"
access "my_tasks", scope: :read, permission: "tasks:view", service_account: false
access "server_status", scope: :read, permission: nil, service_account: true
```

Only tools with an `access` rule can run. A call to any other tool, such as one
added at runtime with `Arbor.MCP.Server.add_tool/3`, fails with JSON-RPC error
code `-32602` ("Unknown tool"). `resources/read` permits declared `ui://` MCP
Apps views, `skill://` files, and declared domain resources or resource
templates that have matching typed `access` rules; any other URI fails with
`-32002` ("Resource not found"). `resources/directory/read` outside `skill://`
also fails with `-32002`. `resources/templates/list` is allowed when resource
templates are declared, and `prompts/list` and `prompts/get` are allowed when
prompts are declared with typed `access` rules. Other `resources/` requests
except `resources/list`, undeclared `prompts/` requests, and all `tasks/`
requests fail with `-32601` ("Method not found"). Refused requests never reach
the MCP server, and a JSON-RPC batch with any refused member runs none of its
members.

## Connecting MCP Inspector in dev

1. Run `mix setup`, or on an existing database run `mix ecto.migrate` followed
   by `mix run apps/goodbase/priv/repo/seeds.exs`. The seeds create the
   `mcp:read` and `mcp:write` scopes and, in dev, a loopback client configured
   by `provision_local_client: true` in `config/dev.exs`. On an existing dev
   database, run the seeds again.
2. Start the server with `mix phx.server` and sign in as a seeded user.
3. Run `npx @modelcontextprotocol/inspector`, choose Streamable HTTP, and enter
   `http://localhost:<port>/accounts/<slug>/mcp` using the port from `just port`
   or `PORT` and the slug of one of the user's accounts. Use the Inspector's
   OAuth flow to register the client, approve consent in the browser, and call
   the endpoint with the issued token.

## Environment variables

Goodbase reads these variables in `app/config/runtime.exs`.

* `MCP_ALLOWED_HOSTS` lists comma-separated `Host` values that the MCP endpoint
  accepts. Unset or blank accepts any host.
* `MCP_ALLOWED_ORIGINS` lists comma-separated `Origin` values that the MCP
  endpoint accepts. Unset or blank adds no extra origins.
* `OAUTH_INTROSPECTION_CLIENT_ID` and `OAUTH_INTROSPECTION_CLIENT_SECRET` are
  optional. Set both to provision a confidential client that can call
  `/oauth/introspect` from a separate resource server. The MCP endpoint checks
  tokens locally and does not need this client. The ID must be a UUID because
  it is the client's primary key. Provisioning returns an error if the ID is
  not a UUID or if only one variable is set.
* `OAUTH_EXTRA_DCR_REDIRECTS` lists comma-separated redirect URIs that dynamic
  client registration accepts in addition to the upstream allowlist and the
  user app's `extra_dcr_redirects`.
* `OAUTH_DCR_ALLOW_ANY_HTTPS` set to `true` lets dynamic client registration
  accept any public `https://` redirect URI. It locks the
  `oauth:dcr_allow_any_https` app setting, which superadmins can otherwise
  toggle at `/admin/settings`.
* `OAUTH_ACCESS_TOKEN_TTL_SECONDS`, `OAUTH_REFRESH_TOKEN_TTL_SECONDS`, and
  `OAUTH_SERVICE_TOKEN_TTL_SECONDS` configure
  [token lifetimes](#token-lifetimes).

In production only:

* `OAUTH_ISSUER` sets the app's public URL with no trailing slash and defaults
  to `https://<PHX_HOST>`. Goodbase binds tokens to
  `<issuer>/accounts/<slug>/mcp`, so this value must match the URL that clients
  connect to. In dev, `runtime.exs` builds the issuer from `PHX_HOST`,
  `PHX_SCHEME`, and `PHX_URL_PORT`.
* `OAUTH_PROVISION_LOCAL_CLIENT` set to `true` provisions the shared loopback
  client for local tools. Leave it unset in production unless you need it.
* `OAUTH_DCR_INITIAL_ACCESS_TOKEN` requires dynamic client registration
  requests to send this value as a bearer token.
* `OAUTH_RATE_LIMIT_PEPPER` sets the secret mixed into dynamic client
  registration rate-limit keys. It defaults to `SECRET_KEY_BASE`.

## Token lifetimes

| `config :goodbase, GoodBase.Oauth` | Default | Applies to |
| --- | --- | --- |
| `access_token_ttl_seconds` | 3600 (1 hour) | Access tokens of every client except service accounts |
| `refresh_token_ttl_seconds` | 2592000 (30 days) | Refresh tokens of the same clients |
| `service_token_ttl_seconds` | 900 (15 minutes) | Access tokens of [service accounts](../auth/service-accounts.md#lifetime), which have no refresh token |

Set lifetimes in `config/user_app.exs`, or override them with the environment
variables above. The app refuses to start if an access or service lifetime is
under 60 seconds, or if the refresh lifetime is shorter than the access
lifetime. Boruta caps access lifetimes at 24 hours and refresh lifetimes at 30
days by default. To exceed those limits, also raise `max_ttl` in
`config :boruta, Boruta.Oauth`.

A new service token lifetime applies on the next start. Goodbase stores the
access and refresh lifetimes on each OAuth client row. New clients receive the
configured values immediately, and `GoodBase.Release.migrate/0` updates
existing client rows, including any lifetime edited by hand in the database.
Issued access tokens keep their original expiry, whereas shortening the refresh
lifetime also expires older refresh tokens so affected users must sign in
again.

## Deploying

The root `app/mix.exs` defines a `goodbase` OTP release that includes every
umbrella app under `apps/`, paired with `app/Dockerfile`,
`app/rel/overlays/bin/{server,migrate,postdeploy,data-migrations,create-superadmin}`, and a
starter `app/fly.toml`.

Build a release locally with `MIX_ENV=prod mix release goodbase`, or build the
container image with `docker build -t goodbase app/`. On Fly.io, replace
`your-app-name` and `PHX_HOST` in `app/fly.toml`, set `DATABASE_URL` and
`SECRET_KEY_BASE`, and configure
[coordinated deployment](../operations/deployment.md) before running
`just deploy production` from the repository root. See
[data migrations](../operations/data-migrations.md) for background work and
approvals.

`GoodBase.Release.migrate/0` runs pending migrations across every discovered
Ecto repo from `GoodBase.Release.repos/0`, honoring
`config :goodbase, GoodBase.Release, exclude_repos: [...]`, provisions OAuth
scopes and clients, and runs any configured post-migration hooks:

```sh
/app/bin/migrate
# or: bin/goodbase eval "GoodBase.Release.migrate()"
```

Register idempotent post-migration hooks in `config/user_app.exs`, or through
keyword-merged `config :goodbase, :extra_release_tasks` from optional apps.
Each hook runs inside `Ecto.Migrator.with_repo(GoodBase.Repo, ...)` without
starting the full app and must return `:ok` or `{:ok, _}`. Any other return
value raises and aborts the deploy. A signed deployment runs each hook inside a
transaction, so a hook that migrates its own schema needs a separate process.
Observability [provisions its storage](../../app/apps/goodbase_observability/README.md#turn-it-on-in-a-release-with-a-shared-database)
this way while collection is enabled. To add your own:

```elixir
config :goodbase, GoodBase.Release,
  post_migrate: [{MyApp.Release, :provision}, {MyApp.Release, :backfill, [:v1]}]
```

Without a release, run the same function with Mix without starting the app:

```sh
MIX_ENV=prod mix run --no-start -e "GoodBase.Release.migrate()"
```

Production requires `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST`,
`MAILER_ADAPTER`, and, when `goodbase_analytics` is enabled,
`GA_API_KEY_SECRET`. Set `MAILER_ADAPTER=disabled`, which is the starter
default in `app/fly.toml`, to boot an HTTPS MCP deployment without email
secrets. That setting uses `Swoosh.Adapters.Logger` with
`log_full_email: false` so email bodies and tokens are never logged.
`OAUTH_INTROSPECTION_CLIENT_ID` and `OAUTH_INTROSPECTION_CLIENT_SECRET` are
optional and needed only when an external resource server calls
`/oauth/introspect`.

To test against cloud agents before deploying, run `amp orb services ensure` in
an Amp orb. `.amp/services.yaml` exposes the dev server over a public HTTPS
portal with `PHX_HOST` wired to the portal host.

Dynamically registered clients that never received a token or consent build up
over time. `GoodBase.Oauth.Registration.prune_unused/0` deletes those older
than `dcr_unused_ttl_seconds`, which defaults to 14 days. Upstream does not
schedule pruning, so a product can run it as a periodic job.

The dynamic client registration rate limit keys on the client IP resolved by
`GoodBaseWeb.ClientIP`. Configure `headers:` and `trusted_proxies:` in
`config/user_app.exs` to match the proxy in front of your deployment, such as
`headers: ["x-forwarded-for"]` or only `"fly-client-ip"` on Fly. A proxy that
forwards a client-supplied copy of a listed header lets a caller spoof their IP
and bypass the rate limit.

## Adding tools in your app

Tools live in a `GoodBase.MCP.Tools` component module. Generate one with:

```sh
mix goodbase.gen.mcp_tool list_invoices --app my_app --permission invoices:view
```

To generate list, get, create, update and delete tools for a new account-scoped record type, with its table and dashboard page, run `mix goodbase.gen.resource Invoice number:string --app my_app --mcp`. See [Getting started](../getting-started.md#4-write-the-app).

Register component modules in `config/user_app.exs` using one of three options.
You can add them directly under `config :goodbase, GoodBase.MCP, components: [MyApp.MCP.InvoiceTools]`
to compose them onto `GoodBase.MCP.DefaultServer` or your custom server at
startup, register them through keyword-merged
`config :goodbase, :extra_mcp_components` for optional apps, or list them inside
your own `GoodBase.MCP.Server` module when you want custom `name:`, `version:`,
and `instructions:` metadata:

```elixir
defmodule MyApp.MCP.InvoiceTools do
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.{Context, Result}

  access "list_invoices", scope: :read, permission: "invoices:view"

  tool "list_invoices", "List the account's invoices" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      scope = Context.current().scope
      {:ok, Result.ok(%{invoices: MyApp.Invoices.list_invoices(scope)}), state}
    end)
  end

  access "create_invoice", scope: :write, permission: "invoices:create"

  tool "create_invoice", "Create an invoice" do
    param(:amount, :integer, required: true)

    run(fn %{amount: amount}, state ->
      scope = Context.current().scope

      case MyApp.Invoices.create_invoice(scope, %{amount: amount}) do
        {:ok, invoice} -> {:ok, Result.ok(%{id: invoice.id}), state}
        {:error, _reason} -> {:ok, Result.error("Could not create the invoice"), state}
      end
    end)
  end
end

defmodule MyApp.MCP.Server do
  use GoodBase.MCP.Server,
    name: "my-app",
    version: "1.0.0",
    instructions: "Work with this account's invoices.",
    components: [MyApp.MCP.InvoiceTools]
end

# config/user_app.exs
config :goodbase, GoodBase.MCP, server: MyApp.MCP.Server
```

### Superadmin MCP (`/admin/mcp`)

`/admin/mcp` is an optional installation-wide MCP endpoint for superadmins. It
has no account in the URL or scope and uses its own RFC 8707 OAuth binding at
`/admin/oauth/authorize` and `/admin/oauth/token`. Account tokens do not work
at `/admin/mcp`, and admin tokens do not work at `/accounts/:slug/mcp`.

`/admin/mcp` answers 404 until you configure `admin_server:` in
`config/user_app.exs` or register admin components or admin skills through
`:admin_components`, `:extra_admin_mcp_components`, `:admin_skills`,
`:extra_admin_mcp_skills`, or an enabled native admin plugin component. When
admin components or skills are present without an explicit `admin_server:`,
Goodbase defaults to `GoodBase.MCP.DefaultAdminServer`. To turn on `/admin/mcp`
explicitly with the built-in admin `whoami` and the six core admin tool
components (`GoodBase.MCP.AdminTools.AccountProfiles`, `.DebugLog`,
`.Workflows`, `.Settings`, `.FeatureFlags`, and `.Users`), add:

```elixir
# config/user_app.exs
config :goodbase, GoodBase.MCP, admin_server: GoodBase.MCP.DefaultAdminServer
```

Optional apps with admin tools each ship a ready-to-use `AdminServer` alongside
the core admin tools: `GoodBase.Issues.MCP.AdminServer`,
`GoodBase.Support.MCP.AdminServer`, and `GoodBase.Analytics.MCP.AdminServer`.
For example:

```elixir
# config/user_app.exs
config :goodbase, GoodBase.MCP, admin_server: GoodBase.Issues.MCP.AdminServer
```

To combine multiple optional apps, pick specific components, or add your own
superadmin tools, declare an admin server with `admin: true` and gate every
tool with `superadmin: true` instead of `permission:`:

```elixir
defmodule MyApp.MCP.AdminServer do
  use GoodBase.MCP.Server,
    admin: true,
    name: "my-app-admin",
    version: "1.0.0",
    default_tools: true,
    components: [
      GoodBase.Issues.MCP.AdminTools,
      GoodBase.Support.MCP.AdminTools,
      GoodBase.Analytics.MCP.AdminTools,
      MyApp.MCP.AdminTools
    ]
end

# config/user_app.exs
config :goodbase, GoodBase.MCP, admin_server: MyApp.MCP.AdminServer
```

`default_tools: true` mounts the six built-in admin tool components ahead of
your own components. Omit `default_tools: true` and list individual modules to
expose a smaller set. `default_tools: true` works only with `admin: true`.

`GoodBase.MCP.Server` always adds `whoami`. Optional plugin tool components,
such as those from the
[Routines plugin](https://github.com/agoodway/goodbase-plugin-routines), can
sit in `components:` beside your own. Follow these rules when writing tools:

* Declare one `access` line before each tool with `scope:` (`:read` or
  `:write`) and `permission:`. Set `permission:` to a name from the
  `GoodBase.Authorization` catalog, or to `nil` for a tool that any connected
  member can call. Writing `permission: nil` explicitly makes open access a
  deliberate choice rather than an omission.
* Pass literal values only to `access/2`: a string tool name, an atom scope,
  and a string or `nil` permission. Declaring two rules for one tool fails at
  compile time.
* Define each referenced permission in a feature module listed under
  `config :goodbase, GoodBase.Authorization, features: [...]`, as described in
  [Adding permissions in your app](../auth/authentication.md#adding-permissions-in-your-app).
  Grant new permissions to existing roles with
  `GoodBase.Authorization.grant_to_template_roles/2` as shown in
  [Giving a new permission to existing roles](../auth/authentication.md#giving-a-new-permission-to-existing-roles).
* Call `GoodBase.MCP.Context.current()` inside a tool handler to read the
  account scope and granted OAuth scopes. It raises outside an MCP request,
  including inside a process spawned by the tool. Pass `.scope` to the same
  context functions your LiveViews call, and guard writes with
  `GoodBase.Authorization.permission_transaction/3`.
* Declare tools and MCP Apps views in `GoodBase.MCP.Tools` components. Domain
  resources, resource templates, and prompts require typed `access` rules
  (`kind: :resource`, `kind: :resource_template`, or `kind: :prompt`). Startup
  fails if a server defines inline tools, if a tool or view lacks an `access`
  rule, if an `access` rule names an entry nobody declares, if a tool links to
  an undeclared view, or if a rule names an unknown permission. The error
  message identifies the offending entry.
* Add `import_deps: [:goodbase]` to your app's `.formatter.exs` so `mix format`
  leaves `access` without parentheses.

### Interactive views (MCP Apps)

Follow the [MCP Apps quickstart](apps/README.md) to generate a standalone
browser view with `--interactive`, or serve a static card as shown below.
[ChatGPT extensions](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/README.md)
are optional.

Goodbase lists a view only when the client advertises the MCP Apps MIME type
and the caller can read the view. Otherwise, a model-visible tool stays
available without its view link. The server checks explicit `resources/read`
calls separately.

Declare the card as a `ui://` resource in a `GoodBase.MCP.Tools` module, give
it an `access` rule like a tool, and link the tool to it:

```elixir
access "show_invoice", scope: :read, permission: "invoices:view"

tool "show_invoice", "Show an invoice" do
  param :id, :string, required: true
  meta %{"ui" => %{"resourceUri" => "ui://invoices/card.html"}}

  run fn %{id: id}, state ->
    invoice = Invoices.get!(GoodBase.MCP.Context.current().scope, id)
    {:ok, GoodBase.MCP.Result.ok(%{total: invoice.total}, %{"invoice" => invoice}), state}
  end
end

access "ui://invoices/card.html", scope: :read, permission: "invoices:view"

resource "ui://invoices/card.html", "Invoice card" do
  mime_type "text/html;profile=mcp-app"
  read fn %{uri: uri}, state -> {:ok, GoodBase.MCP.Result.view(uri, @card_html), state} end
end
```

`GoodBase.MCP.Result.ok/2` puts the second map in the result's `_meta`, which
the host passes to the card and keeps out of the model's context. The first map
remains the text and structured content, so the tool still works in clients
that display no card. `GoodBase.MCP.Result.view/3` accepts the card's
`_meta.ui` policy (`csp`, `permissions`, `domain`, and `prefersBorder`) as its
third argument. Every `resources/read` of a view checks its scope and
permission just like a tool call. The host sandboxes the HTML, and Goodbase
does not sanitize it, so build views only from trusted templates.

### Agent skills

The endpoint can also serve
[Agent Skills](https://github.com/modelcontextprotocol/ext-skills), which are
directories containing a `SKILL.md` file that teach an agent how to combine
your tools. Point the configuration at a skill directory:

```elixir
# config/user_app.exs
config :goodbase, GoodBase.MCP, skills: {:my_app, "priv/skills"}
```

`skills:` accepts a path, `{app, path}` inside that app's directory, or a list
of paths and tuples. Using `{app, path}` also works in an OTP release. At boot,
`GoodBase.MCP.Supervisor` loads every skill with `Arbor.MCP.Skills.load_all/2`.
An invalid skill prevents the app from starting, just like an invalid server.
Edit a skill and restart the app to publish changes. Agents read skills with
`skills/list`, `skills/get`, and `resources/read` or `resources/directory/read`
on `skill://` URIs. Those requests require `mcp:read` and no role permission,
so every connected member and every service account with `mcp:read` can read
every skill. Keep account data out of skill files.

### Testing your server

Set `config :goodbase, GoodBase.MCP, server:` to your server module in
`config/user_app.exs` so every environment, including test, uses it. Upstream
tests do not overwrite that setting permanently; they install their own fixture
server only while they run. Test your tools the way a client calls them. Obtain
a token through the OAuth flow, or build one as `GoodBaseWeb.OauthFlow` does in
upstream test support, and POST a JSON-RPC `tools/call` to
`/accounts/<slug>/mcp` with `Authorization: Bearer <token>`. For tools that
accept service accounts, also test with a key from
`GoodBase.AccountsFixtures.service_account_api_key_fixture/2`.

### Tracing agent calls

Each authorized JSON-RPC message emits `[:goodbase, :mcp, :request]` telemetry
before it runs, with `account_id`, `user_id`, `client_id`,
`service_account_id`, `credential_id`, `method`, `name` for the tool or
resource URI, `rpc_id`, and any OpenTelemetry `gen_ai.conversation.id` and
`gen_ai.tool.call.id` sent in `params._meta` mapped to `conversation_id` and
`tool_call_id`. When the debug log is enabled, `GoodBaseWeb.DebugLog.MCPHandler`
stores every request except notifications with `correlation_id` set to
`conversation_id`, so filtering `/admin/debug-log` by that ID lists all calls
in one conversation. Goodbase never stores tool arguments or results in the
debug log.

### Redirect URIs for other clients

Dynamic client registration accepts loopback redirects and redirect URIs on the
upstream allowlist, including Claude, Cursor, Grok, VS Code, Amp, and
Antigravity. ChatGPT requires an
[explicit opt-in](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/oauth.md).
Clients using client ID metadata documents need no allowlist entry. To allow
more redirect URIs, append yours with `extra_dcr_redirects` rather than
replacing `dcr_redirect_allowlist`, so future upstream entries still apply:

```elixir
config :goodbase, GoodBase.Oauth,
  extra_dcr_redirects: ["https://client.example.com/oauth/callback"]
```

A deployment can add redirect URIs at runtime with `OAUTH_EXTRA_DCR_REDIRECTS`
without a code change. To let any cloud agent register, enable "Allow any HTTPS
redirect at registration" at `/admin/settings`, or set
`OAUTH_DCR_ALLOW_ANY_HTTPS=true`, or configure `dcr_allow_any_https: true`.
This option stays off by default because enabling it allows anyone to register
a client that redirects to a site they control, leaving only the consent screen
between that client and a user's grant.

### Turning it off

Set `enabled: false` in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.MCP, enabled: false
```

Set `enabled: false` in `config/user_app.exs`, not `runtime.exs`, because the
router decides MCP routes at compile time. Recompile with `mix compile --force`.
When disabled, Goodbase removes all MCP routes, all account and admin MCP
metadata, authorize, and token endpoints, and skips starting
`GoodBase.MCP.Supervisor`. Remove the sidebar's MCP item as well:

```elixir
config :goodbase_web, :dashboard_nav, account: [items: [mcp: false]]
```

The shared OAuth server at `/oauth/*` and
`/.well-known/oauth-authorization-server` stays active because users and
service accounts rely on it for the JSON API. Seeds and
`GoodBase.Release.migrate/0` still provision API scopes and clients without the
MCP scopes.

To remove the OAuth routes as well, disable `GoodBase.Oauth` in the same file
and recompile:

```elixir
config :goodbase, GoodBase.Oauth, enabled: false
```

Provisioning then becomes a no-op while the OAuth tables and migrations remain.
Users lose access to the JSON API; see [JSON API](../clients/json-api.md).

