# OAuth and MCP

Goodbase ships an OAuth 2.1 authorization server and an MCP endpoint, one per
account, at `/accounts/<slug>/mcp`. Claude, Cursor and MCP Inspector
connect to it with OAuth (PKCE, refresh tokens, dynamic client registration,
client ID metadata documents). A token is bound to one user and one account's
MCP URL. It does not work against another account's endpoint, and browser
session cookies are not accepted there.

For new ChatGPT connections, [allow the ChatGPT callbacks](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/oauth.md)
before upgrading. Existing grants keep working without this change.

Each account has its own authorization server, whose issuer is the account's
MCP URL. Its metadata is at
`/.well-known/oauth-authorization-server/accounts/<slug>/mcp`, and the
endpoint's protected-resource metadata is at
`/.well-known/oauth-protected-resource/accounts/<slug>/mcp` and
`/accounts/<slug>/mcp/.well-known/oauth-protected-resource`. Its authorize and
token endpoints (`/accounts/<slug>/oauth/authorize`, `/accounts/<slug>/oauth/token`)
bind every request to that account, so a client that does not send the RFC
8707 `resource` parameter still gets a token for that account only. The shared
`/oauth/authorize` and `/oauth/token` still require `resource`. Authorization
responses carry the RFC 9207 `iss` parameter, and the metadata advertises
client ID metadata documents.

Software that runs without a person (scripts, CI, server-to-server agents)
uses a [service account](../auth/service-accounts.md) API key instead:
`Authorization: Bearer sk_sa_...`. The key needs `mcp:read`, `mcp:write` or
both, chosen when it is made at `/dashboard/accounts/<slug>/service-accounts`,
and works only on its own account's endpoint. An access token from the service
account's OAuth client, requested for that endpoint, works the same way. The service account does not need
`mcp:connect` itself, but the account's allowed permissions must include it: an
account limited to a list without `mcp:connect` answers 404 to keys and people
alike. Each tool then checks the service account's permissions. A service account
can also use an [OAuth client](../auth/service-accounts.md#oauth-clients) with the
`client_credentials` grant, and send the short-lived token it gets.

Each member finds the endpoint URL at `/dashboard/accounts/<slug>/mcp` (the
"MCP" item in the sidebar, for members with `mcp:connect`), with setup
snippets for common clients, the server's tools and whether their roles allow
each, and the OAuth clients they connected to that account. Revoking a client
there deletes its remembered consent and revokes its access and refresh
tokens for that account (`GoodBase.Oauth.Grants`), so its next call fails.

A fresh clone answers with one tool, `whoami`, which returns who is calling (the
user's email, or the service account's ID and name), the account's name and slug,
and the granted scopes. Your app adds tools without editing `apps/goodbase` or `apps/goodbase_web`.

Every tool call is checked twice: the token's or key's scope (`mcp:read` or
`mcp:write`; write does not imply read), and the caller's permissions in
that account. For a user these come from their roles. For a service account they
are its assigned permissions that the installation offers to API keys.
A user needs the `mcp:connect` permission to connect at all;
Admin and Member roles have it by default. A user who lacks it gets a 404, the
same as for an account that does not exist. A call the caller may not make is
refused with a JSON-RPC error with code `-32003` that names the missing
permission. Permissions are read on every request, so a role change applies to
the next call without a new token. The endpoint refuses a POST that is not
`application/json` with 415. Every tool is listed in `tools/list`; the check
happens when it is called.

A tool with a `permission:` accepts service accounts. Add
`service_account: false` to its `access` rule to keep it for people. A tool with
`permission: nil` refuses service accounts with `-32003` unless its rule says
`service_account: true`:

    access "list_invoices", scope: :read, permission: "invoices:view"
    access "my_tasks", scope: :read, permission: "tasks:view", service_account: false
    access "server_status", scope: :read, permission: nil, service_account: true

Only tools with an `access` rule run. A call to any other tool, for example one
added to the running server with `Arbor.MCP.Server.add_tool/3`, is refused with
a JSON-RPC error with code `-32602` ("Unknown tool"). A `resources/read` of
anything but a declared MCP Apps view or a `skill://` file (see "Agent
Skills"), and a `resources/directory/read` outside `skill://`, are refused with
`-32002` ("Resource not found"). Any other `resources/` request (except
`resources/list`), and any `prompts/` or `tasks/` request, is refused with
`-32601` ("Method not found"). None
reaches the server, and a batch with a refused member runs none of its
members.

### Connecting MCP Inspector in dev

1. Run `mix setup`, or on an existing database `mix ecto.migrate` and then
   `mix run apps/goodbase/priv/repo/seeds.exs`. The seeds create the
   `mcp:read` and `mcp:write` scopes and, in dev, a loopback client
   (`provision_local_client: true` in `config/dev.exs`). On an existing dev
   database, run the seeds again.
2. Start the server with `mix phx.server` and sign in as a seeded user.
3. Run `npx @modelcontextprotocol/inspector`, choose Streamable HTTP, and enter
   `http://localhost:<port>/accounts/<slug>/mcp`, with the port from
   `just port` or `PORT` and the slug of one of the user's accounts. Use the
   Inspector's OAuth flow: it registers itself, opens the consent screen in the
   browser, and then calls the endpoint with its token.

### Environment variables

Read in `config/runtime.exs`.

* `MCP_ALLOWED_HOSTS`: comma-separated `Host` values the MCP endpoint accepts.
  Unset or blank means any host.
* `MCP_ALLOWED_ORIGINS`: comma-separated `Origin` values the MCP endpoint
  accepts. Unset or blank means no extra origins.
* `OAUTH_INTROSPECTION_CLIENT_ID` and `OAUTH_INTROSPECTION_CLIENT_SECRET`:
  optional. Set both to provision a confidential client that may call
  `/oauth/introspect`, for a separate resource server; the MCP endpoint checks
  tokens itself and does not need it. The id must be a UUID (it is the
  client's primary key). Provisioning returns an error when the id is not a
  UUID or only one of the two is set.
* `OAUTH_EXTRA_DCR_REDIRECTS`: comma-separated redirect URIs dynamic client
  registration accepts, in addition to the upstream list and the user app's
  `extra_dcr_redirects`.
* `OAUTH_DCR_ALLOW_ANY_HTTPS`: `true` lets dynamic client registration accept
  any `https://` redirect URI. It locks the `oauth:dcr_allow_any_https` app
  setting, which superadmins can otherwise turn on at `/admin/settings`.
* `OAUTH_ACCESS_TOKEN_TTL_SECONDS`, `OAUTH_REFRESH_TOKEN_TTL_SECONDS` and
  `OAUTH_SERVICE_TOKEN_TTL_SECONDS`: see [token lifetimes](#token-lifetimes).

In production only:

* `OAUTH_ISSUER`: the app's public URL, with no trailing slash. Defaults to
  `https://<PHX_HOST>`. Tokens are bound to `<issuer>/accounts/<slug>/mcp`, so
  it must be the URL clients connect to. In dev the issuer is built from
  `PHX_HOST`, `PHX_SCHEME` and `PHX_URL_PORT`.
* `OAUTH_PROVISION_LOCAL_CLIENT`: `true` provisions the shared loopback client
  for local tools. Leave it unset in production unless you need it.
* `OAUTH_DCR_INITIAL_ACCESS_TOKEN`: when set, dynamic client registration
  requires this bearer token.
* `OAUTH_RATE_LIMIT_PEPPER`: secret mixed into the keys of the registration
  rate limit. Defaults to `SECRET_KEY_BASE`.

### Token lifetimes

| `config :goodbase, GoodBase.Oauth` | Default | Applies to |
| --- | --- | --- |
| `access_token_ttl_seconds` | 3600 (1 hour) | Access tokens of every client except service accounts |
| `refresh_token_ttl_seconds` | 2592000 (30 days) | Refresh tokens of the same clients |
| `service_token_ttl_seconds` | 900 (15 minutes) | Access tokens of [service accounts](../auth/service-accounts.md#lifetime), which have no refresh token |

Set them in `config/user_app.exs`, or with the environment variables above,
which win. The app does not start with an access or service lifetime under 60
seconds, or a refresh lifetime shorter than the access lifetime. The upper
limits are 24 hours for access and 30 days for refresh. To go higher, also raise
`max_ttl` in `config :boruta, Boruta.Oauth`.

A service lifetime applies from the next start. The other two are stored on each
OAuth client. New clients get them at once, and `GoodBase.Release.migrate/0`
updates the existing ones, including any lifetime edited by hand in the
database. Access tokens already issued keep their expiry. A shorter refresh
lifetime also ends older refresh tokens, so those people sign in again.

### Deploying

The root `app/mix.exs` defines a `goodbase` OTP release that includes every
umbrella app under `apps/`, paired with `app/Dockerfile`,
`app/rel/overlays/bin/{server,migrate}`, and a starter `app/fly.toml`.

Build a release locally with `MIX_ENV=prod mix release goodbase`, or build the
container image with `docker build -t goodbase app/`. On Fly.io, replace
`your-app-name` and `PHX_HOST` in `app/fly.toml`, set `DATABASE_URL` and
`SECRET_KEY_BASE`, and configure [coordinated deployment](../operations/deployment.md) before running `just deploy` from the repository root. See [data migrations](../operations/data-migrations.md) for background work and approvals.

`GoodBase.Release.migrate/0` runs pending migrations across every discovered
Ecto repo (`GoodBase.Release.repos/0`, respecting
`config :goodbase, GoodBase.Release, exclude_repos: [...]`), provisions OAuth
scopes and clients, and runs any configured post-migration hooks:

    /app/bin/migrate
    # or: bin/goodbase eval "GoodBase.Release.migrate()"

Register idempotent post-migration hooks in `config/user_app.exs` (or via
keyword-merged `config :goodbase, :extra_release_tasks` from optional apps).
Each hook runs inside `Ecto.Migrator.with_repo(GoodBase.Repo, ...)` without
starting the full app and must return `:ok` or `{:ok, _}`; any other return
value raises and aborts the deploy:

    config :goodbase, GoodBase.Release,
      post_migrate: [{MyApp.Release, :provision}, {MyApp.Release, :backfill, [:v1]}]

Without a release, run the same function with Mix, without starting the app:

    MIX_ENV=prod mix run --no-start -e "GoodBase.Release.migrate()"

Production requires `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST`,
`MAILER_ADAPTER`, and (when `goodbase_analytics` is enabled) `GA_API_KEY_SECRET`.
Set `MAILER_ADAPTER=disabled` (the starter default in
`app/fly.toml`) to boot an HTTPS MCP deployment without email secrets; it uses
`Swoosh.Adapters.Logger` with `log_full_email: false` so email bodies and
tokens are never logged. `OAUTH_INTROSPECTION_CLIENT_ID` and `_SECRET` are
optional and only needed if an external resource server calls
`/oauth/introspect`.

To test against cloud agents before deploying,
run `amp orb services ensure` in an Amp orb: `.amp/services.yaml` exposes the
dev server over a public HTTPS portal with `PHX_HOST` wired to the portal host.

Dynamically registered clients that never got a token or a consent pile up.
`GoodBase.Oauth.Registration.prune_unused/0` deletes those older than
`dcr_unused_ttl_seconds` (14 days by default). Upstream does not schedule it; a
product can run it as a periodic job.

The client-registration rate limit keys on the client IP from
`GoodBaseWeb.ClientIP`. Set its `headers:` and `trusted_proxies:` in
`config/user_app.exs` to the proxy actually in front of your deployment, for
example `headers: ["x-forwarded-for"]` or only `"fly-client-ip"` on Fly. A
proxy that passes on a client-supplied copy of a listed header lets a caller
choose their own IP and sidestep the limit.

### Adding tools in your app

Tools live in a `GoodBase.MCP.Tools` component module. Generate one with:

    mix goodbase.gen.mcp_tool list_invoices --app my_app --permission invoices:view

Register component modules in `config/user_app.exs` either directly with
`config :goodbase, GoodBase.MCP, components: [MyApp.MCP.InvoiceTools]` (which
composes onto `DefaultServer` or your custom server at startup), via the
keyword-merged `config :goodbase, :extra_mcp_components, ...` for optional apps,
or inside your own `GoodBase.MCP.Server` module when you want custom server
metadata (`name:`, `version:`, `instructions:`):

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

### Superadmin MCP (`/admin/mcp`)

`/admin/mcp` is an optional installation-wide MCP endpoint for superadmins,
with no account in the URL or scope and its own RFC 8707 OAuth binding
(`/admin/oauth/authorize` and `/admin/oauth/token`). Account tokens cannot be
used at `/admin/mcp`, and admin tokens cannot be used at `/accounts/:slug/mcp`.

It answers 404 until `admin_server:` is configured in `config/user_app.exs`.
To turn it on with the built-in admin `whoami` plus account profile, debug log,
workflow, app settings, feature flag, and user tools
(`GoodBase.MCP.AdminTools.AccountProfiles`, `.DebugLog`, `.Workflows`,
`.Settings`, `.FeatureFlags`, `.Users`):

    # config/user_app.exs
    config :goodbase, GoodBase.MCP, admin_server: GoodBase.MCP.DefaultAdminServer

If you keep one of the optional apps with admin tools, each ships its own
ready-to-use `AdminServer` alongside the core admin tools
(`GoodBase.Issues.MCP.AdminServer`, `GoodBase.Support.MCP.AdminServer`, or
`GoodBase.Analytics.MCP.AdminServer`), for example:

    # config/user_app.exs
    config :goodbase, GoodBase.MCP, admin_server: GoodBase.Issues.MCP.AdminServer

To combine multiple optional apps, choose specific components, or add your own
superadmin tools, declare an admin server with `admin: true` and gate every
tool with `superadmin: true` instead of `permission:`:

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

`default_tools: true` adds the built-in admin tools listed above, before your
own components. Leave it out and list the modules you want to offer fewer of
them. It works only with `admin: true`.

`GoodBase.MCP.Server` always adds `whoami`. The routines tool components (see
"Routines") can sit in `components:` beside your own. Rules for tools:

* Every tool needs one `access` line before it, with `scope:` (`:read` or
  `:write`) and `permission:`. `permission:` is a name from the
  `GoodBase.Authorization` catalog, or `nil` for a tool any connected member may
  call. It is written out so that it is a decision, not an omission.
* `access/2` takes literal values only: a string tool name, an atom scope and a
  string or `nil` permission. Two rules for one tool fail at compile time.
* The permission named in `access` must be in a feature module listed under
  `config :goodbase, GoodBase.Authorization, features: [...]`, as in "Adding
  permissions in your app". Existing roles get it through
  `Authorization.grant_to_template_roles/2`, as described above.
* In a tool, `GoodBase.MCP.Context.current()` returns the account scope and the
  OAuth scopes. It raises outside an MCP request, for example in a process the
  tool spawned. Pass `.scope` to the same context functions your pages call, and
  guard writes with `Authorization.permission_transaction/3`.
* Declare tools and MCP Apps views in components. Other resources, templates
  and prompts need typed `access` rules. Inline server tools fail at startup,
  as does a tool or view with no `access` rule, a rule for a
  tool that does not exist, a tool linked to a view nobody declares, and a
  permission that is not in the catalog. The message names the tool.
* To have `mix format` leave `access` without parentheses, add
  `import_deps: [:goodbase]` to your app's `.formatter.exs`.

### Interactive views (MCP Apps)

Follow the [MCP Apps quickstart](apps/README.md) to generate a
standalone browser view with `--interactive`, or serve a static card as below.
[ChatGPT extensions](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/README.md) are optional.

Goodbase lists a view only when the client advertises the MCP Apps MIME type
and the caller can read the view. Otherwise, a model-visible tool stays
available without its view link. The server checks explicit reads separately.

Declare the card as a `ui://` resource in a
tools module, give it an `access` rule like a tool's, and link the tool to it:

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

`Result.ok/2` puts the second map in the result's `_meta`, which the host
hands to the card and keeps out of the model's context. The first map is still
the text and structured content, so the tool works in clients that show no
card. `Result.view/3` takes the card's `_meta.ui` policy (`csp`,
`permissions`, `prefersBorder`) as its third argument. Every `resources/read`
of a view checks its scope and permission, like a tool call. The host
sandboxes the HTML; Goodbase does not sanitize it, so build it from trusted
templates.

### Agent Skills

The endpoint can also serve [Agent Skills](https://github.com/modelcontextprotocol/ext-skills):
directories with a `SKILL.md` that teach an agent a workflow, such as how to use
your tools together. Point the config at a directory of them:

    # config/user_app.exs
    config :goodbase, GoodBase.MCP, skills: {:my_app, "priv/skills"}

`skills:` takes a path or `{app, path}` inside that app's directory, which also
works in a release. At boot every skill under it is loaded with
`Arbor.MCP.Skills.load_all/2`; an invalid skill stops the app from starting,
as an invalid server does. Edit a skill and restart to publish the change.
Agents reach them with `skills/list`, `skills/get` and `resources/read` or
`resources/directory/read` of `skill://` URIs. These need the `mcp:read`
scope and no permission, so every member who may connect can read every
skill, and so can every service account with an `mcp:read` credential. Keep account
data out of them.

### Testing your server

Point `config :goodbase, GoodBase.MCP, server:` at your server module in
`config/user_app.exs`, so every environment, test included, serves it. Upstream
tests do not change that setting for you: they install their own fixture
server only while they run. Test your tools the way a client calls them: get a
token through the OAuth flow (or build one as `GoodBaseWeb.OauthFlow` in the
upstream test support does) and POST a JSON-RPC `tools/call` to
`/accounts/<slug>/mcp` with `Authorization: Bearer <token>`. For a tool that
service accounts may call, also test with a key from
`GoodBase.AccountsFixtures.service_account_api_key_fixture/2`.

### Tracing agent calls

Each JSON-RPC message the endpoint authorizes emits `[:goodbase, :mcp,
:request]` telemetry before it runs, with `account_id`, `user_id`,
`client_id`, `service_account_id`, `credential_id`, `method`, `name` (the tool or resource URI), `rpc_id`, and the
OpenTelemetry `gen_ai.conversation.id` and `gen_ai.tool.call.id` an agent sent
in `params._meta`, as `conversation_id` and `tool_call_id`. With the debug log
on, every request (not notifications) is stored there, and its correlation id
is the conversation id, so filtering `/admin/debug-log` by it lists one
conversation's calls. Arguments and results are never stored.

### Redirect URIs for other clients

Dynamic client registration accepts loopback redirects and redirect URIs on an
allowlist (Claude, Cursor, Grok, VS Code, Amp and a few others).
ChatGPT requires an [explicit opt-in](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/oauth.md).
Clients that use client ID metadata documents need no entry. To accept more,
append yours; do not restate the upstream list, so entries added upstream
later still apply:

    config :goodbase, GoodBase.Oauth,
      extra_dcr_redirects: ["https://client.example.com/oauth/callback"]

A deployment adds its own with `OAUTH_EXTRA_DCR_REDIRECTS` without a code
change. To let any cloud agent register, turn on "Allow any HTTPS redirect at
registration" at `/admin/settings` (`oauth:dcr_allow_any_https`, or
`OAUTH_DCR_ALLOW_ANY_HTTPS=true`, or `dcr_allow_any_https: true` in config).
It stays off by default: with it on, anyone can register a client that
redirects to a site they control, and only the consent screen stands between
that client and a user's grant.

### Turning it off

Set `enabled: false` in `config/user_app.exs`:

    config :goodbase, GoodBase.MCP, enabled: false

Set it there, not in `runtime.exs`: the routes are decided at compile time. Then recompile (`mix compile --force`). With it
off there are no MCP routes, and no metadata, authorize or token endpoints for
an account's or the admin MCP server. The MCP supervisor does not start.
Remove the sidebar's MCP item too:

    config :goodbase_web, :dashboard_nav, account: [items: [mcp: false]]

The shared OAuth server (`/oauth/*` and `/.well-known/oauth-authorization-server`)
stays, because people and service accounts use it for the JSON API. The seeds and
`GoodBase.Release.migrate/0` still provision its API scopes and clients, without
the MCP scopes.

To remove the OAuth routes too, turn off `GoodBase.Oauth` in the same file and
recompile:

    config :goodbase, GoodBase.Oauth, enabled: false

Provisioning then does nothing. The OAuth tables and migrations stay. People lose
access to the API: see [JSON API](../clients/json-api.md).

