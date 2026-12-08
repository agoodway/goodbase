# OAuth and MCP server design

## Intent

Every product cloned from goodbase should start with a working MCP endpoint that Claude, ChatGPT, Cursor and other clients can connect to with OAuth, one endpoint per account at `/accounts/:account_slug/mcp`.

Goodroutines already has this (`/home/tbrewer/Work/goodway/goodroutines/app`, commit `2d4929a`): a Boruta OAuth 2.1 authorization server and an Arbor MCP server mounted behind a bearer-token plug. Pagefoo (`/home/tbrewer/Work/goodway/pagefoo/app`) has an older copy of the same OAuth code with a few later additions. Bring the generic part into goodbase's upstream apps, and give user apps a way to add their own tools without editing upstream code.

## Goals

- An OAuth 2.1 authorization server in goodbase: PKCE authorization code flow, refresh tokens, dynamic client registration (DCR), client ID metadata documents (CIMD), revocation, introspection, RFC 9728 and RFC 8414 discovery, a consent screen.
- Tokens are bound to one account's MCP URL and one user.
- An MCP endpoint over Streamable HTTP at `/accounts/:account_slug/mcp`, served by Arbor.
- A fresh clone connects and answers with no user-app code: goodbase ships a default server with one tool, `whoami`.
- A user app adds tools by writing its own server module and naming it in config.
- Every tool call is checked twice: the token's OAuth scope, and the user's role permissions in that account.
- A product can turn the whole feature off with config.

## Non-goals

- The goodroutines tools (`FlowTools`, `ActionTools`, `AgentTools`), Jido, and the flow registry.
- The stdio transport.
- The client-side `CredentialStore` (for this app connecting out to other MCP servers).
- Pagefoo's `mcp:admin` scope, MCP health endpoint, `ex_mcp` transport, SSE and topology code.
- MCP resources, resource templates and prompts in user components. Tools only.
- Hiding tools from `tools/list` by permission. Every tool is listed; a call the user may not make is refused.
- A dashboard page listing or revoking connected clients.
- OpenID Connect sign-in for third parties. Boruta's OIDC tables come with its migrations; no OIDC endpoints are routed.

## Anti-goals

- A user app having to edit `apps/goodbase` or `apps/goodbase_web` to add a tool, a scope rule, or a permission.
- A tool that is reachable with no scope or permission rule because someone forgot to declare one.
- A Member-role user doing through MCP what the dashboard would refuse.
- A token for one account working against another account's endpoint.
- Browser session cookies being accepted at the MCP endpoint.

## Constraints

- `apps/goodbase` and `apps/goodbase_web` are upstream apps: generic, extended through config, behaviours and hooks, never depending on a user app.
- Arbor composes tools at compile time (`use Arbor.MCP.Server.DSL, components: [...]`). Upstream apps compile before the user app, so goodbase cannot build a server from a config list of tool modules. The server module that names a user app's tools must live in the user app.
- Goodbase module prefix is `GoodBase` / `GoodBaseWeb`; OTP apps are `:goodbase` and `:goodbase_web`. Goodroutines is a single app, so each ported module is placed in one of the two.
- Goodroutines checks membership with `AccountContext.full_member?/2`, which goodbase does not have. Goodbase has `GoodBase.Authorization` (roles and permissions, added 2026-12-07) and `GoodBase.Accounts.Scope` with `permissions` and `owner?`.
- Follow `app/AGENTS.md`.

## Approaches

1. **Port into the two upstream apps; the user app owns the server module (picked).** OAuth and MCP core go in `apps/goodbase`, HTTP surface in `apps/goodbase_web`. Goodbase ships a default server. A user app defines its own with `use GoodBase.MCP.Server, components: [...]` and points config at it. Costs: Boruta and Arbor become dependencies of every goodbase product.
2. **A third upstream app, `apps/goodbase_mcp`.** Lets a product drop the app. But the OAuth routes, consent page and login redirect live in `goodbase_web`'s router and session, so the new app would need router hooks back into it: more surface to keep stable across rebases, for an opt-out a config flag gives more cheaply. Rejected.
3. **Runtime tool registration.** Goodbase owns one server and dispatches `tools/list` and `tools/call` by hand to modules from config. No user-side server module, but it reimplements what Arbor's DSL does (schemas, annotations, resources, prompts). Rejected.

Access model, chosen separately: **OAuth scopes plus role permissions.** Scopes only (goodroutines today) lets a Member call write tools the dashboard denies. Permissions only loses the read/write distinction clients show at consent.

## Design

### Source and placement

Goodroutines is the base for every ported file. Rename `GoodRoutines` to `GoodBase`, `GoodRoutinesWeb` to `GoodBaseWeb`, and split:

| Goodroutines | Goodbase |
|---|---|
| `GoodRoutines.Oauth` and `GoodRoutines.Oauth.*` (`Clients`, `Consent`, `MetadataCache`, `MetadataDocument`, `Provisioning`, `RateLimit`, `Registration`, `ResourceOwners`, `TokenResource`) | `apps/goodbase`, `GoodBase.Oauth.*` |
| `GoodRoutines.Core.MCP.Scope`, `Authorization`, `Result` | `apps/goodbase`, `GoodBase.MCP.*`, reworked as below |
| The `Arbor.MCP.Server.Runtime` child in `GoodRoutines.Core.Supervisor` | `apps/goodbase`, `GoodBase.MCP.Supervisor` |
| `GoodRoutinesWeb.Oauth.*` controllers, `authorize_html`, `Oauth.ConsentLive` | `apps/goodbase_web`, `GoodBaseWeb.Oauth.*` |
| `GoodRoutinesWeb.Plugs.CacheBody`, `OauthBasicCredentials`, `OauthCors` | `apps/goodbase_web`, `GoodBaseWeb.Plugs.*` |
| `GoodRoutinesWeb.MCP.AuthPlug`, `Error`, `LoadAccount` | `apps/goodbase_web`, `GoodBaseWeb.MCP.*` |
| Boruta migrations `20261125114215` to `20261125114231`, and `20261125114256_create_mcp_oauth_binding` | `apps/goodbase/priv/repo/migrations`, new timestamps after `20261207220100` |
| `test/good_routines_web/controllers/oauth_test.exs`, `test/good_routines/core/mcp_oauth_test.exs`, `test/support/mcp_case.ex` | the matching test dirs, adapted |

Anything in `GoodRoutines.Oauth*` that reads the web endpoint's config (for example `RateLimit` falling back to the endpoint's `secret_key_base`) must not make `:goodbase` depend on `:goodbase_web`. Read such values from `:goodbase` config, set in `runtime.exs`.

Taken from pagefoo, on top of the goodroutines base:

- `"jwks_uri"` is **not** taken: it advertises `/openid/jwks`, and no OIDC endpoints are routed here.
- `Provisioning.provision/0` returns an error with an HTTPS issuer unless `OAUTH_INTROSPECTION_CLIENT_ID` and `OAUTH_INTROSPECTION_CLIENT_SECRET` are set (pagefoo `oauth/provisioning.ex`, the `Oauth.https_issuer?()` clause).
- A telemetry event for each DCR attempt (pagefoo `oauth/registration.ex` calls `Telemetry.dcr/2`). Emit it as a plain `:telemetry.execute([:goodbase, :oauth, :dcr], ...)` with the result class and reason; do not port pagefoo's `MCP.Telemetry` module.

Dependencies: `{:boruta, "~> 2.3.8"}` and `{:arbor_mcp, "~> 2.0.0-rc.7"}` in `apps/goodbase`. (`boruta` version follows pagefoo, the newer pin; my call.)

### Server modules and the extension point

`GoodBase.MCP.Server` is a `__using__` macro that wraps `Arbor.MCP.Server.Handler` and `Arbor.MCP.Server.DSL`, passes `name`, `version`, `instructions` and `components` through, always prepends `GoodBase.MCP.Tools.Core` to the components, and defines `init/1`.

```elixir
defmodule MyApp.MCP.Server do
  use GoodBase.MCP.Server,
    name: "my-app",
    version: "1.0.0",
    instructions: "…",
    components: [MyApp.MCP.InvoiceTools]
end

config :goodbase, GoodBase.MCP, server: MyApp.MCP.Server
```

`GoodBase.MCP.DefaultServer` is the same macro with no extra components and is the default value of `server:`. `GoodBase.MCP.Supervisor` starts `Arbor.MCP.Server.Runtime` with the configured module as `handler:`, reading config at start so the user app's module is used.

A tool module uses `GoodBase.MCP.Tools`, which wraps the Arbor handler and DSL and adds one macro, `access/2`:

```elixir
defmodule MyApp.MCP.InvoiceTools do
  use GoodBase.MCP.Tools

  access "list_invoices", scope: :read, permission: "invoices:view"
  tool "list_invoices", "List the account's invoices" do
    run fn _args, state -> … end
  end

  access "create_invoice", scope: :write, permission: "invoices:create"
  tool "create_invoice", "Create an invoice" do
    …
  end
end
```

- `scope:` is required: `:read` (`mcp:read`) or `:write` (`mcp:write`). Write does not imply read, as in goodroutines.
- `permission:` is required and is either a catalog permission name or `nil`. `nil` means "any member who may connect"; it has to be written out so it is a decision, not an omission.
- `access/2` accumulates into a module attribute exposed as `__mcp_access__/0`. It is kept out of the tool's `_meta`, which clients can read. (My call, over Arbor's `meta/1`.)

`GoodBase.MCP.Policy` builds the tool-to-rule map for the configured server: the union of `__mcp_access__/0` over its components. It is validated when `GoodBase.MCP.Supervisor` starts, and startup fails with a message naming the tool when:

- a tool the server exposes has no `access` rule,
- an `access` rule names a tool that does not exist,
- a `permission:` is not in the `GoodBase.Authorization` catalog,
- a tool is declared inline in the server module rather than in a component (it would have no `access` rule),
- the server declares a resource, resource template or prompt. Only tools are supported for now: `access` and the request checks cover tools only, and an unruled resource would break the anti-goals. (My call. Extending `access` to them is later work.)

How `Policy` enumerates the server's tools and components (Arbor generates `__mcp_dsl_component__/0` on DSL modules) is left to the builder. This replaces goodroutines' hardcoded `@tool_scopes` and its "lists must match" test.

`GoodBase.MCP.Tools.Core` holds `whoami`: `access "whoami", scope: :read, permission: nil`. It returns the user's email, the account's name and slug, and the granted OAuth scopes.

### Request context

`GoodBase.MCP.Context` replaces goodroutines' `MCP.Scope` (renamed so it does not read as `GoodBase.Accounts.Scope`):

```elixir
%GoodBase.MCP.Context{scope: %GoodBase.Accounts.Scope{}, oauth_scopes: ["mcp:read"]}
```

`scope` is a full account scope from `GoodBase.Authorization.load_scope/2`, so a tool handler passes `Context.current().scope` to the same context functions the dashboard calls. `Context.current/0` reads it from `Arbor.MCP.Server.Context`, as goodroutines' `Scope.current/0` does. There is no stdio transport, so it never returns `nil` inside a tool.

### The MCP endpoint

`GoodBaseWeb.MCP.AuthPlug` follows goodroutines' plug, with these checks in order on every request except a CORS preflight:

1. A bearer token is present. Otherwise 401 `invalid_request`.
2. Boruta accepts the token, it is bound to this account's MCP URL (`TokenResource`), and its user exists. Otherwise 401 `invalid_token`.
3. `GoodBase.Authorization.load_scope/2` succeeds for the user and account, and the scope holds `mcp:connect`. Otherwise 404, the same response as an account that does not exist.
4. The OAuth scope covers the request (`Policy`, goodroutines' `Authorization.authorize/2` rules: a `tools/call` needs its tool's scope, anything else needs any MCP scope, a batch needs every member allowed). Otherwise 403 `insufficient_scope` with the missing scopes.
5. For a `tools/call` whose tool has a `permission:`, the scope holds it. Otherwise the call is refused as a JSON-RPC error for that request id, with a message naming the missing permission. It is not an OAuth challenge: signing in again would not help. The HTTP shape of that refusal, and how a batch with one refused call is answered, is left to the builder; no refused call may reach the handler.

Permissions are resolved on every request, so a role change takes effect on the next call without a new token.

The principal is the user id and the tenant is the account id, as in goodroutines.

### Permissions

A new upstream feature `GoodBase.Authorization.Features.Mcp`, added to the upstream list after Roles:

| Feature | Permission | Admin | Member |
|---|---|---|---|
| MCP | `mcp:connect` Connect AI clients to this account over MCP | yes | yes |

Existing accounts get `mcp:connect` on their Admin and Member template roles through `GoodBase.Authorization.grant_to_template_roles/2`, called from the migration or a release step; which one is left to the builder, following whatever the roles work established.

The consent screen is not an account picker, as in goodroutines: the account comes from the client's `resource` parameter, and the code and token are bound to that URL. Where goodroutines' `AuthorizeController` and `ConsentLive` call `AccountContext.full_member?/2`, goodbase checks that the user is a member of that account holding `mcp:connect`. `load_scope/2` takes a `Scope` and an `Account`: build the scope with `Scope.for_user/1` first.

### Routes

Added to `GoodBaseWeb.Router` exactly as in goodroutines' router: the `:oauth_public` and `:mcp` pipelines, the `/accounts/:account_slug/mcp` match, the four `.well-known` routes and their `OPTIONS`, `/oauth/register|token|revoke|introspect`, `/oauth/authorize` behind `:require_authenticated_user`, and `live "/oauth/consent"` in the `:require_authenticated_user` live session.

All of them sit inside `if Application.compile_env(:goodbase_web, :mcp, true)`, the pattern `dev_routes` already uses. When it is `false`, `GoodBase.MCP.Supervisor` and the OAuth `MetadataCache` are also not started (`config :goodbase, GoodBase.MCP, enabled: false`). One documented switch should set both; how is left to the builder.

Goodroutines' router sets a Content-Security-Policy that goodbase's does not. Do not add one here. The authorize redirect page (`authorize_html/redirect.html.heex`) must work without it.

### Config

Keys move from `config :good_routines, :oauth` to `config :goodbase, GoodBase.Oauth`, and from `config :good_routines, GoodRoutines.Core.MCP` to `config :goodbase, GoodBase.MCP`. Values, defaults, the DCR redirect allowlist and the environment variables (`OAUTH_ISSUER`, `OAUTH_PROVISION_LOCAL_CLIENT`, `OAUTH_DCR_INITIAL_ACCESS_TOKEN`, `OAUTH_RATE_LIMIT_PEPPER`, `OAUTH_INTROSPECTION_CLIENT_ID`, `OAUTH_INTROSPECTION_CLIENT_SECRET`, `MCP_ALLOWED_HOSTS`, `MCP_ALLOWED_ORIGINS`) are goodroutines' unchanged. `MCP_TRANSPORT` is dropped. `provision_local_client: true` in dev so MCP Inspector connects.

A user app extends the DCR redirect allowlist with `extra_dcr_redirects: [...]`, appended to the upstream list. It does not restate the list, for the reason the roles design gives for features: restating would drop entries added upstream later.

### Provisioning

`GoodBase.Oauth.Provisioning.provision/0` inserts the `mcp:read` and `mcp:write` scopes and the configured clients, and is idempotent. It runs where goodroutines runs it, not at boot: from `apps/goodbase/priv/repo/seeds.exs`, and from a new `GoodBase.Release.provision_oauth/0` for deployments (goodbase has no `Release` module yet; add one with `migrate/0` and `provision_oauth/0`, modelled on goodroutines' `release.ex`). An existing dev database gets the scopes by running the seeds again. It does nothing when the feature is disabled. A boot-time run was rejected because a missing introspection variable would then stop an HTTPS deployment from starting. (My call.)

### Docs

`app/README.md` gets a section: connecting a client in dev, the environment variables, writing a server module and a tool module in a user app, and running `provision_oauth` on deploy, and turning the feature off.

## Testing

- Port goodroutines' OAuth and MCP-OAuth tests, adapted to roles.
- New tests: `Policy` validation (each failure case), `access/2`, the permission check in `AuthPlug` (a Member without the permission is refused, a role change takes effect on the next request, a user without `mcp:connect` gets 404), authorize and consent refusing a user without `mcp:connect` in the requested account, a server with a resource or prompt failing startup, provisioning being idempotent, the disabled switch.
- A user-app tool module is simulated in test support, the way the roles work tests configured features.
- Drive the consent flow once in a browser with the `verify-goodbase` skill, and connect MCP Inspector or an equivalent scripted client through the full flow.

## Left to the builder

- Order of work and how the port is split into commits.
- The points marked "left to the builder" above.
- Whether `GoodBase.MCP.Result` is kept as a helper for tool modules or folded into `GoodBase.MCP.Tools`.
- Adapting the ported LiveView and templates to goodbase's components and layouts.
