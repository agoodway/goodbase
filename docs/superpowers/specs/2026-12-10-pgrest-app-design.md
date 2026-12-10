# PgRest app design

## Intent

[PgRest](https://hex.pm/packages/pgrest) (`agoodway/pgrest`, `~> 0.8.0`) embeds a PostgREST v14-compatible REST API directly inside a Phoenix or Plug application using Ecto and PostgreSQL, with no separate PostgREST sidecar. Clients such as `@supabase/postgrest-js` can filter, sort, paginate, embed relationships, mutate rows, and call RPC functions directly against registered Ecto schemas while the host application keeps control over exposure, tenancy, and authorization.

Add PgRest to Goodbase as an optional, **default-off** upstream umbrella app, `apps/goodbase_pgrest`. When left off, it starts nothing, exposes no endpoints, and adds zero runtime overhead. When a product turns it on in `config/user_app.exs`, it bridges Goodbase's existing API keys, account scoping, role permissions, rate limiting, CORS, debug log, and metrics straight into `PgRest` so the product can expose PostgREST APIs by declaring resource schemas rather than hand-writing CRUD controllers.

## Goals

- Ship `apps/goodbase_pgrest` (`:goodbase_pgrest`, `GoodBase.PgRest` / `GoodBase.PgRestWeb`) depending on `{:pgrest, "~> 0.8.0"}` from Hex, with zero edits to `apps/goodbase` or `apps/goodbase_web` and zero database migrations.
- Stay completely off by default (`config :goodbase_pgrest, enabled: false`): no `PgRest.Registry` process, no Postgres catalog introspection, no endpoints, and no telemetry handlers until enabled in `config/user_app.exs`.
- Provide a thin `GoodBase.PgRest.Resource` wrapper over `PgRest.Resource` that declares per-operation Goodbase permissions and enforces account scoping (both read/write query filtering and server-forced `account_id` assignment) without hiding or forking `PgRest.Resource`'s options and callbacks.
- Provide a thin `GoodBase.PgRest.Function` wrapper over `PgRest.Function` for declared RPCs with the same `scope:` / `permission:` model, and keep introspected functions fail-closed unless explicitly permitted.
- Authenticate requests with Goodbase's existing API keys (`Authorization: Bearer sk_...`) by default, enforce both API key scopes (`api:read`, `api:write`) and member permissions on every touched resource, embed, junction, mutation, and RPC call, and validate every named permission against `GoodBase.Authorization.Catalog` at startup.
- Return PostgREST-shaped JSON errors (`code`, `details`, `hint`, `message` plus `Proxy-Status`) for Goodbase-layer 401, 403, and 429 responses so `@supabase/postgrest-js` and other PostgREST clients handle them cleanly.
- Support opting out of `:api_key` mode into PgRest's native Postgres RLS mode (`rls:` + dedicated non-privileged `repo:`) or a custom auth plug when a product needs database-level RLS or anonymous public reads.
- Let a product that never wants PgRest delete `apps/goodbase_pgrest` and run `mix deps.unlock --unused` with nothing else breaking.

## Non-goals

- Mounting PgRest under `/api/v1` or integrating it into `GoodBaseWeb.ApiSpec`, Swagger UI, or `clients/cli`. Hand-written `/api/v1` endpoints keep their OpenAPI contract and Rust CLI coverage check; PgRest serves its own prefix (`/rest/v1` by default).
- A browser UI, LiveView query explorer, or `/admin/pgrest` inspector page in v1.
- Automatic `GoodBase.Audit` entries for PgRest mutations. `GoodBase.Audit.log/4` runs inside the write transaction; a post-request telemetry listener would not be atomic with SQL writes and would drop entries on crash. Products that require atomic audit trails on a write keep that write on a context-backed `/api/v1` endpoint or use a Postgres trigger/RPC with `write_settings`.
- Browser cookie/session authentication on the PgRest endpoint. Bearer credentials avoid CSRF exposure on `POST`/`PATCH`/`DELETE`.
- Multiple configured mounts in v1 config. Config manages one default mount (`/rest/v1`); products that want a second mount (for example a separate public RLS endpoint) can start a named `PgRest.Registry` and wire `GoodBase.PgRestWeb.Plug` directly.
- Adding example tables or migrations to production databases.

## Anti-goals

- `apps/goodbase` or `apps/goodbase_web` depending on `:goodbase_pgrest` or naming any of its modules.
- Any database table exposed without explicitly opting in as a resource module.
- A resource using `GoodBase.PgRest.Resource` silently dropping its `account_id` filter when the author defines a custom `scope/2` or `changeset/3`.
- A client forging or reassigning `account_id` in a `POST`, `PUT`, or `PATCH` payload.
- Authenticated authorization denials returning HTTP 401 instead of 403 (PgRest's default `anonymous?/2` checks `context.role`, which is unset under Goodbase scopes).
- Running `PgRest.Plug.init/1` on every HTTP request or routing PgRest bodies through `GoodBaseWeb.Endpoint`'s `Plug.Parsers`.

## Constraints

- **Ownership boundary (`AGENTS.md`):** `apps/goodbase` and `apps/goodbase_web` stay generic and untouched. `apps/goodbase_pgrest` plugs in exclusively through existing extension points: `:pre_parser_plugs`, `GoodBase.Accounts`, `GoodBase.Authorization`, `GoodBaseWeb.Plugs.RateLimit`, `GoodBaseWeb.ApiCors.origins/0`, `GoodBase.DebugLog.register/1`, and `GoodBaseWeb.Telemetry.register_metrics/1`.
- **Elixir version:** `pgrest` `~> 0.8.0` requires `elixir: "~> 1.19"`. All other `pgrest` runtime dependencies (`plug`, `telemetry`, `ecto`, `ecto_sql`, `postgrex`, `jason`, `nimble_parsec`) already match `app/mix.lock` with no overrides.
- **Umbrella boot order:** User apps depend on `:goodbase_pgrest`, so OTP starts `:goodbase_pgrest` before the user app. `PgRest.Registry` calls `:application.get_key(otp_app, :modules)` synchronously in `start_link/1`, which returns `:undefined` if `otp_app` is not loaded yet. `GoodBase.PgRest.Application` must call `Application.load(otp_app)` before validating policies or starting `PgRest.Registry`.
- **Pre-parser endpoint hook (`GoodBaseWeb.Plugs.EndpointPlugs`):** `EndpointPlugs` runs before `Plug.Parsers` and `Plug.Session`, and calls `plug.init(opts)` on every request. The PgRest plug must keep `init/1` trivial, short-circuit on `enabled?` and mount prefix in `call/2`, and read pre-initialized `PgRest.Plug` and `CORSPlug` options cached in `:persistent_term`.
- **Raw request bodies (`PgRest` v0.8.0):** Leaving bodies unparsed before `PgRest.Plug` lets PgRest enforce `max_body_bytes` with its own 413 `54000` response and read `application/x-www-form-urlencoded` `VARIADIC` RPC parameters, `text/plain`, `text/xml`, and `application/octet-stream` without colliding with `Plug.Parsers`.
- **`PgRest.Resource` compile hooks:** `PgRest.Resource` uses a `@before_compile` hook to inject default `scope/2` and `changeset/3` only when absent, records `custom_scope?` and `custom_changeset?` in `__pgrest_config__/0`, and derives `writable`, `writable_fields`, and `restricted_columns?` from `__pgrest_effective__/0` (cached in `:persistent_term` via `PgRest.Resource.effective_columns/3`). `GoodBase.PgRest.Resource` must wrap `scope/2` and `changeset/3` **before** `PgRest.Resource`'s `@before_compile` and override `__pgrest_effective__/0` **after** it so `custom_scope?`, `custom_changeset?`, `writable`, `restricted_columns?`, and the default changeset stay consistent.
- **`PgRest.Registry` introspection matching:** `PgRest.Registry` requires `repo:` (and `authorization:` in `mode: :app` when `only:`/`except:` are omitted) inside `:introspect`, and `PgRest.Plug` returns `500 PGRSTX00` on every request if `introspect[:authorization]` differs from the plug's `:authorization`.
- **Quality gates (`app/.doctor.exs`):** Umbrella-wide `mix doctor` enforces 100% `@moduledoc` and 80% `@doc` coverage. Every function injected by `GoodBase.PgRest.Resource` and `GoodBase.PgRest.Function` must carry `@doc` or `@doc false` so `mix check` passes without adding ignore rules.
- **`PgRest.Authorization` callbacks:** Implementing only `authorize/4` gates both resources (`:read`, `:create`, `:update`, `:delete`, `:explain`) and `%PgRest.Function{}` (`:execute`, `:explain`) without overriding `aggregates:` or `count:` defaults. Implementing `authorize_query/5` disables `aggregates` and `count` unless explicitly returned per call and still requires `authorize/4` for RPC `:execute`.
- **Reserved PgRest context keys:** `PgRest` overwrites `repo`, `authorization`, `max_limit`, `max_embed_depth`, `aggregates`, `plan_enabled`, `count_modes`, `graph`, `postgis`, `authenticated?`, `path`, `root?`, `relationship`, and `embed` on context maps. Goodbase context keys must not collide with these names.
- **PgRest `anonymous?/2` default:** Without `rls:`, `PgRest.Plug` decides 401 vs 403 on `42501` using `anonymous?: (conn, context -> boolean)`, which defaults to checking `context.role in [nil, :anon, "anon"]`. Because Goodbase passes `scope` rather than `role`, the plug must override `anonymous?:`.

## Approaches

1. **Optional default-off umbrella app mounted via `:pre_parser_plugs` (picked).**
   Lives in `apps/goodbase_pgrest`, depends on `:goodbase`, `:goodbase_web`, and `{:pgrest, "~> 0.8.0"}`. Zero edits to `goodbase` or `goodbase_web`, clean body handling before `Plug.Parsers`, clean deletion, and zero cost when disabled.
2. **Mount inside `GoodBaseWeb.Router` under `/api/v1`.**
   Clashes with `GoodBaseWeb.ApiAccess` startup validation, `OpenApiSpex` / `just cli spec`, `Plug.Parsers` body consumption, and `/api/v1` CORS headers. Rejected.
3. **Add `pgrest` directly to `apps/goodbase_web` behind a flag.**
   Forces every product to compile `pgrest` even when unused and prevents removing it without editing upstream apps. Rejected.

## Design

### App structure and dependencies

`apps/goodbase_pgrest/mix.exs`:

- OTP app: `:goodbase_pgrest`, `mod: {GoodBase.PgRest.Application, []}`
- Elixir requirement: `elixir: "~> 1.19"`
- Dependencies:
  - `{:goodbase, in_umbrella: true}`
  - `{:goodbase_web, in_umbrella: true}`
  - `{:pgrest, "~> 0.8.0"}`
- No `priv/repo/migrations` directory and no `ecto_repos` config needed.

Module layout:

```text
apps/goodbase_pgrest/lib/
  goodbase/
    pgrest.ex                      # public config/status helpers (enabled?/0, mount_path/0, registry/0)
    pgrest/
      application.ex               # conditional startup when enabled: true
      supervisor.ex                # supervises PgRest.Registry
      config.ex                    # reads & validates :goodbase_pgrest config, caches Plug opts
      resource.ex                  # `use GoodBase.PgRest.Resource` thin wrapper
      function.ex                  # `use GoodBase.PgRest.Function` thin wrapper
      authorization.ex             # `PgRest.Authorization` implementation (authorize/4)
      policy.ex                    # startup catalog validation for resources & functions
      debug_log/
        handler.ex                 # GoodBase.DebugLog.Handler for [:pgrest, ...] events
      metrics.ex                   # GoodBaseWeb.Telemetry metrics definitions
  goodbase_web/
    pgrest/
      plug.ex                      # pre-parser endpoint plug (fast-path, CORS, auth, rate limit, PgRest.Plug)
      auth_plug.ex                 # Goodbase API key authentication with PostgREST error responses
      cors.ex                      # PostgREST-aware CORS wrapper using GoodBaseWeb.ApiCors.origins/0
      context.ex                   # context_builder/2 and anonymous?/2 for PgRest.Plug
      error.ex                     # PostgREST-shaped JSON error responder + Proxy-Status header
```

### Default-off lifecycle and activation

`app/config/config.exs` sets:

```elixir
# PgRest (apps/goodbase_pgrest, optional, default off): PostgREST v14-compatible
# REST API over Ecto schemas. Enable in config/user_app.exs; delete
# apps/goodbase_pgrest and remove this config if unused.
config :goodbase_pgrest, enabled: false
```

`config.exs` does **not** add `goodbase_pgrest` to `:pre_parser_plugs` while it is off (matching `goodbase_routines` and `goodbase_webhooks`, which stay out of active pipelines until opted in). Instead, `config.exs` includes a short commented-out snippet showing the `config/user_app.exs` lines to turn it on:

```elixir
# config/user_app.exs
config :goodbase_pgrest,
  enabled: true,
  otp_app: :my_app

config :goodbase_web, :pre_parser_plugs,
  pgrest: {GoodBase.PgRestWeb.Plug, []}
```

Behavior when `enabled: false` (default):

- `GoodBase.PgRest.Application.start/2` starts an empty `GoodBase.PgRest.Supervisor` (no `PgRest.Registry`, no `:persistent_term` plug config, no `DebugLog` or `Telemetry` registration).
- Even if `:pre_parser_plugs` still lists `pgrest: {GoodBase.PgRestWeb.Plug, []}`, `GoodBase.PgRestWeb.Plug.call/2` checks `GoodBase.PgRest.enabled?()` first and returns `conn` untouched.

Behavior when `enabled: true`:

1. `GoodBase.PgRest.Config.validate!/0` checks `:goodbase_pgrest` options (non-root `mount_path`, valid `auth` mode, `otp_app:` or `modules:` / `functions:` / `introspect:` presence, no unknown top-level keys, and no mismatched `introspect[:authorization]`). When `otp_app:` is configured, `Application.load(otp_app)` runs first (ignoring `{:already_loaded, _}` and raising `ArgumentError` if the app does not exist) so `:application.get_key(otp_app, :modules)` succeeds even when `:goodbase_pgrest` starts before the user app.
2. When `introspect:` is configured, `Config` defaults `introspect[:repo]` to the configured `:repo` and (unless `mode: :rls`) defaults `introspect[:authorization]` to the configured `:authorization`, keeping `PgRest.Registry` and `PgRest.Plug` in sync.
3. `GoodBase.PgRest.Policy.validate!/0` verifies every permission declared on registered `GoodBase.PgRest.Resource` / `GoodBase.PgRest.Function` modules and in `function_permissions:` exists in `GoodBase.Authorization.Catalog` (raising `ArgumentError` on mismatch, matching `GoodBaseWeb.ApiAccess.validate_routes!/0`).
4. `GoodBase.PgRest.Config.refresh!/0` calls `PgRest.Plug.init/1` and `CORSPlug.init/1` once with the resolved options and stores the initialized opts (along with normalized mount path segments) in `:persistent_term`. `GoodBase.PgRest.Config.clear!/0` erases that key when the supervisor terminates (matching `PgRest.Registry.terminate/2`) so tests never leak cached state.
5. Registers `GoodBase.PgRest.DebugLog.Handler` with `GoodBase.DebugLog.register/1` and `GoodBase.PgRest.Metrics` with `GoodBaseWeb.Telemetry.register_metrics/1`.
6. Starts `GoodBase.PgRest.Supervisor` with `{PgRest.Registry, registry_opts}` (plus a lightweight lifecycle cleaner or `Application.stop/1` cleanup for `:persistent_term`).

Because `:goodbase` and `:goodbase_web` are dependencies of `:goodbase_pgrest`, `GoodBase.Repo`, `GoodBase.Authorization.Catalog`, `GoodBase.DebugLog`, and `GoodBaseWeb.Telemetry` are already up before `GoodBase.PgRest.Application.start/2` runs.

### Thin Resource wrapper (`GoodBase.PgRest.Resource`)

Users define an Ecto schema with `use GoodBase.PgRest.Resource`:

```elixir
defmodule MyApp.API.Task do
  use Ecto.Schema
  use GoodBase.PgRest.Resource,
    permissions: [
      read: "tasks:view",
      create: "tasks:create",
      update: "tasks:manage",
      delete: "tasks:manage"
    ]

  import Ecto.Changeset
  import Ecto.Query

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "tasks" do
    field :title, :string
    field :status, :string, default: "open"
    field :deleted_at, :utc_datetime
    belongs_to :account, GoodBase.Accounts.Account
    timestamps(type: :utc_datetime)
  end

  @impl PgRest.Resource
  def scope(query, _context), do: where(query, [t], is_nil(t.deleted_at))

  @impl PgRest.Resource
  def changeset(task, params, _context) do
    task
    |> cast(params, [:title, :status], force_changes: true)
    |> validate_required([:title])
  end
end
```

Options accepted by `use GoodBase.PgRest.Resource`:

| Option | Default | Effect |
| --- | --- | --- |
| `permissions:` | required (unless `auth: :rls` or custom `authorization:` handles plain `PgRest.Resource`) | Keyword list mapping operations (`:read`, `:create`, `:update`, `:delete`, optional `:explain`) to a literal permission string in `GoodBase.Authorization.Catalog` or `nil` (any member with `api_keys:use`). |
| `allow:` | derived from `permissions:` keys (excluding `:explain`) | Passed to `PgRest.Resource`. When passed explicitly, every operation in `allow:` must have a `permissions:` entry, and no extra resource operation may appear in `permissions:` (compile-time `ArgumentError`). |
| `account_scoped:` | `true` | When `true`, wraps `scope/2` and `changeset/3` to enforce tenant isolation on `account_field:`. Set `false` explicitly for global/shared read-only tables or RLS-managed tables. |
| `account_field:` | `:account_id` | The Ecto schema field holding the account foreign key when `account_scoped: true`. Checked at compile time against `__schema__(:fields)`. |
| All other `PgRest.Resource` options | unchanged | `custom_params:`, `after_load:`, `unique_key:`, `readable:`, `writable:`, `relationships:` pass straight through to `use PgRest.Resource`. |

#### Compile-time guarantees and `@before_compile` ordering

`GoodBase.PgRest.Resource.__using__/1` registers `@before_compile GoodBase.PgRest.Resource` **before** invoking `use PgRest.Resource, pgrest_opts`, and registers a second small post-hook `@before_compile GoodBase.PgRest.Resource.PostCompile` **after** `use PgRest.Resource`:

1. **`GoodBase.PgRest.Resource.__before_compile__/1` (runs before `PgRest.Resource`'s hook):**
   - Validates `account_field:` exists in `__schema__(:fields)` when `account_scoped: true`.
   - Raises `ArgumentError` if `account_scoped: true` and an explicit `writable: [...]` list includes `account_field:`.
   - When `account_scoped: true`:
     - **Scope wrapping:** If the module defined `scope/2`, marks it `defoverridable scope: 2` and wraps it so the returned query is always intersected with `where(query, [r], field(r, ^@account_field) == ^account_id)` (preserving any `{:error, %PgRest.Error{}}` return). If the module did not define `scope/2`, defines `scope/2` with the account predicate. If `context[:account]` is absent, returns `{:error, %PgRest.Error{status: 403, code: "42501", message: "Missing account context"}}` (fail-closed).
     - **Changeset wrapping:** If the module defined `changeset/3`, marks it `defoverridable changeset: 3` and wraps it: on `:create` and `:upsert` (`context[:operation] in [:create, :upsert]`), calls `Ecto.Changeset.force_change(cs, @account_field, account.id)` (using `force_change/3` so the tenant field is always written even if it matches a struct default); on `:update`, calls `Ecto.Changeset.delete_change(cs, @account_field)` so `PATCH` never modifies ownership. Custom `changeset/3` callbacks must not list `@account_field` in `cast/4` or `validate_required/2` (matching `app/AGENTS.md`). If the module did not define `changeset/3`, defines a default changeset that casts `__pgrest_effective__().writable_fields` with `force_changes: true` and applies the same `force_change` / `delete_change` rule.
   - Emits `@doc false def __goodbase_pgrest__/0` returning `%{permissions: ..., account_scoped?: ..., account_field: ...}`.
2. **`PgRest.Resource`'s `@before_compile` (runs second):**
   - Sees `scope/2` and `changeset/3` defined on account-scoped resources, setting `custom_scope?: true` and `custom_changeset?: true` in `__pgrest_config__/0`.
3. **`GoodBase.PgRest.Resource.PostCompile.__before_compile__/1` (runs third):**
   - When `account_scoped: true` and `writable:` was `:all`, marks `__pgrest_effective__/0` `defoverridable` and redefines it to pass `(__schema__(:fields) -- __schema__(:redact_fields) -- [@account_field])` into `PgRest.Resource.effective_columns(__MODULE__, @pgrest_readable, writable_fields)`. That keeps `writable` (`MapSet` of strings), `writable_fields`, `restricted_columns?: true`, `virtual_sources`, and `:persistent_term` caching consistent so any client payload naming `@account_field` fails with `403` `42501`.

Because `account_scoped: true` sets `custom_scope?: true` and removes `@account_field` from `writable:`:

- Keyless tables and SQL views need `unique_key: [...]` (or `account_scoped: false`), or `PgRest.Registry` refuses to start.
- `VOLATILE` RPC functions returning an account-scoped resource must set `result_scope: :none`.
- `account_scoped: true` assumes a surrogate primary key (`id`), as Goodbase schemas use; `PUT` requires all primary-key columns in the request payload, which would conflict with a non-writable `@account_field` inside a composite primary key.

Every function injected by `GoodBase.PgRest.Resource` and `GoodBase.PgRest.Function` carries `@doc` or `@doc false` so `mix doctor` passes cleanly.

Plain `use PgRest.Resource` modules remain fully supported: when using a custom `authorization:` module or `auth: :rls`, a product does not have to use `GoodBase.PgRest.Resource`. Under the default `GoodBase.PgRest.Authorization`, a plain `PgRest.Resource` without `__goodbase_pgrest__/0` is denied (fail-closed).

### Thin Function wrapper (`GoodBase.PgRest.Function`)

For declared RPC functions:

```elixir
defmodule MyApp.API.Functions.ArchiveCompletedTasks do
  use GoodBase.PgRest.Function,
    schema: "public",
    name: "archive_completed_tasks",
    params: [{"before_date", "date"}],
    returns: {:scalar, "integer"},
    volatility: :volatile,
    scope: :write,
    permission: "tasks:manage"
end
```

- Validates `scope:` (`:read | :write`) and `permission:` (literal string or `nil`) at compile time using `GoodBase.Authorization.Rule.validate!/2` — the exact same rule contract as `GoodBaseWeb.ApiAccess` and `GoodBase.MCP.Tools`.
- Delegates all remaining options (`schema:`, `name:`, `params:`, `returns:`, `volatility:`, `ordered:`, `result_scope:`) to `use PgRest.Function`.
- Emits `__goodbase_pgrest_rule__/0` returning a `%GoodBase.Authorization.Rule{}` for channel `"api"`.
- Note on tenancy inside RPCs: PgRest's `result_scope: :stored_rows` filters returned resource rows against `scope/2`, while scalar/void or `result_scope: :none` functions run SQL directly. To make tenant context available inside SQL functions and triggers during writes, products can also use PgRest's `write_settings:` callback (or pass explicit `account_id` / session settings).

For introspected functions (`introspect:` configured on the registry, where `%PgRest.Function{module: nil}`), `GoodBase.PgRest.Authorization` denies `:execute` by default unless `config :goodbase_pgrest, function_permissions:` explicitly maps `{"schema", "name"}` (or `{"schema", "name", arity}`) to `[scope: :read | :write, permission: "..." | nil]`. Those permissions are validated against `GoodBase.Authorization.Catalog` at startup too.

### HTTP pipeline (`GoodBase.PgRestWeb.Plug`)

The plug runs in `GoodBaseWeb.Endpoint` via `config :goodbase_web, :pre_parser_plugs` (before `Plug.Parsers` and `Plug.Session`).

Request flow:

1. **Fast-path guard:** Read cached mount config from `:persistent_term` (`nil` when `enabled: false`). If `nil` or `not List.starts_with?(conn.path_info, prefix)` (default `["rest", "v1"]`; root `"/"` is rejected in `Config.validate!/0`), return `conn` immediately.
2. **Prefix rewrite:** Move the mount segments from `path_info` into `script_name` (matching `BrowserErrorForward` and `Beacon`), so `PgRest.Plug` sees mount-relative paths (`/`, `/tasks`, `/rpc/add_them`).
3. **CORS (`GoodBase.PgRestWeb.Cors`):** Runs **before** authentication using `CORSPlug` options pre-initialized in `Config.refresh!/0`, so browser preflight `OPTIONS` requests (which carry no `Authorization` header) succeed and error responses still carry CORS headers for allowed origins.
   - Uses `config :goodbase_pgrest, :cors_origins` when set, falling back to `GoodBaseWeb.ApiCors.origins()` (`config :goodbase_web, :cors_origins` / `CORS_ORIGINS`).
   - `credentials: false` (bearer tokens only).
   - Allowed methods: `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS`.
   - Allowed headers: `Authorization`, `Content-Type`, `Accept`, `Prefer`, `Range`, `Range-Unit`, `Accept-Profile`, `Content-Profile`, `If-None-Match`, `If-Match`.
   - Exposed headers: `Content-Range`, `Content-Location`, `Location`, `Preference-Applied`, `Content-Profile`, `Proxy-Status`, `Retry-After`.
   - A CORS preflight (`OPTIONS` with `Access-Control-Request-Method`) is answered and halted by `CORSPlug`.
   - A non-preflight `OPTIONS` request passes through `CORSPlug` untouched: in `:api_key` mode it hits authentication so anonymous callers cannot enumerate table names via `OPTIONS /<table>`; in `:rls` mode it reaches `PgRest.Plug`.
4. **Authentication (by configured `auth:` mode):**
   - **`auth: :api_key` (default):** `GoodBase.PgRestWeb.AuthPlug` validates `Authorization: Bearer <token>` through `GoodBase.Accounts.verify_api_token/1`, confirms `user.confirmed_at != nil`, `account.status == :active`, loads `GoodBase.Authorization.load_scope/2`, checks `GoodBase.Authorization.can?(scope, "api_keys:use")`, calls `GoodBase.Accounts.touch_api_key/1`, and assigns `current_api_key`, `current_account_user`, `current_user`, `current_account`, and `current_scope`. Failures halt via `GoodBase.PgRestWeb.Error`.
   - **`auth: :rls`:** Skips `AuthPlug` and delegates JWT/role handling to `PgRest.Plug`'s `rls:` option (requires `rls:` and a non-privileged `repo:` in config).
   - **`auth: {PlugModule, opts}`:** Runs a user-supplied Plug for custom auth schemes.
5. **Rate limiting:** Runs `GoodBaseWeb.Plugs.RateLimit` with `bucket: rate_limit_bucket` (default `:api`, configurable to a custom bucket or `false` to disable), `by: :api_key` (falls back to IP when no API key is assigned, such as in `:rls` mode), and `format: {GoodBase.PgRestWeb.Error, :rate_limited}` (`RateLimit` already sets `retry-after` and halts `conn`).
6. **Request metadata for DebugLog:** When `conn.assigns[:current_account]` is present, sets `Logger.metadata(pgrest_account_id: account.id)` around `PgRest.Plug.call/2` and restores any previous value in `try ... after` so `GoodBase.PgRest.DebugLog.Handler` attaches `account_id` to `[:pgrest, ...]` telemetry entries.
7. **Dispatch to `PgRest.Plug`:** Calls `PgRest.Plug.call(conn, cached_pgrest_opts)` and halts `conn`.

### PostgREST-shaped errors (`GoodBase.PgRestWeb.Error`)

All errors produced before `PgRest.Plug` (auth failures, rate limits) delegate to `PgRest.Responder.error(conn, %PgRest.Error{}) |> Plug.Conn.halt()` (`PgRest.Responder.error/2` sends the response without halting). That guarantees the exact four-field JSON envelope (`code`, `details`, `hint`, `message`), `content-type: application/json; charset=utf-8`, `proxy-status: PostgREST; error=<code>`, and `conn.private[:pgrest_error_code]` that `PgRest` itself emits:

```json
{
  "code": "PGRST301",
  "details": null,
  "hint": null,
  "message": "Invalid or missing API key"
}
```

| Failure | HTTP status | `code` | Constructor / headers |
| --- | --- | --- | --- |
| Missing `Authorization: Bearer ...` header | `401` | `"PGRST302"` | `PgRest.Error.token_required/0` (`WWW-Authenticate: Bearer`) |
| Invalid, revoked, or expired API key; unconfirmed user; inactive account | `401` | `"PGRST301"` | `PgRest.Error.invalid_token(:decode, "Invalid API key")` (`WWW-Authenticate: Bearer error="invalid_token", ...`) |
| Valid API key whose member lacks `api_keys:use` | `403` | `"42501"` | `%PgRest.Error{status: 403, code: "42501", message: "Insufficient permissions"}` |
| Key lacks `api:read` / `api:write` or member lacks resource/function permission (returned by `PgRest.Plug` via `GoodBase.PgRest.Authorization`) | `403` | `"42501"` | Handled by `PgRest.Plug` (`Proxy-Status: PostgREST; error=42501`) |
| Rate limit exceeded | `429` | `"PGRST429"` | `%PgRest.Error{status: 429, code: "PGRST429", message: "Too many requests. Please try again later."}` (`Retry-After` already set by `GoodBaseWeb.Plugs.RateLimit`) |

### Context builder and `anonymous?/2`

`GoodBase.PgRestWeb.Context`:

- **`build/2` (`context_builder:`):** Returns:
  ```elixir
  %{
    scope: conn.assigns[:current_scope],
    account: conn.assigns[:current_account],
    user: conn.assigns[:current_user],
    account_user: conn.assigns[:current_account_user],
    api_key: conn.assigns[:current_api_key]
  }
  ```
  None of these keys collide with PgRest's reserved context keys. When a product configures its own `context_builder:`, it can call `GoodBase.PgRestWeb.Context.build(conn, opts)` and merge extra keys.
- **`anonymous?/2` (`anonymous?:`):** Returns `is_nil(context[:scope])`. Under `:api_key` auth, `scope` is always loaded before `PgRest.Plug` runs, so every authorization denial returns `403` rather than `401`.

### Authorization (`GoodBase.PgRest.Authorization`)

Implements `PgRest.Authorization` with `authorize/4` (not `authorize_query/5`, so `Prefer: count=` and `aggregates:` stay controlled by the plug's own options rather than being implicitly disabled).

How `authorize/4` decides:

1. **Require authenticated Goodbase caller:** Extract `%{scope: %Scope{} = scope, api_key: %{scopes: key_scopes}}` from `context`. If absent, deny (`{:error, "Authentication required"}`).
2. **Resource operations (`resource_module` is an atom, `operation` in `[:read, :create, :update, :delete, :explain]`):**
   - Look up `resource_module.__goodbase_pgrest__().permissions`. If the module does not export `__goodbase_pgrest__/0` or has no entry for `operation`, deny.
   - Determine required API key scope:
     - `:read`, `:explain` -> `"api:read"`
     - `:create`, `:update`, `:delete` -> `"api:write"`
   - Check `GoodBase.Authorization.Rule.scope_granted?/2` against `key_scopes`. Write does not imply read (and PgRest automatically invokes `authorize/4` for `:read` whenever a write uses filters, `return=representation`, `Prefer: count=`, conflict targets, or `Location`).
   - Check `GoodBase.Authorization.Rule.permitted?/2` against `scope` (`permission: nil` allows any member with `api_keys:use`; Owner holds all permissions).
3. **RPC function execution (`%PgRest.Function{} = function`, `operation` in `[:execute, :explain]`):**
   - `:explain` is denied unless explicitly enabled via a custom `authorization:` module.
   - For `:execute`:
     - If `function.module` exports `__goodbase_pgrest_rule__/0`, check that `%Rule{}` against `key_scopes` and `scope`.
     - Otherwise (introspected function with `module: nil`), look up `{function.schema, function.name, length(function.params)}` then `{function.schema, function.name}` in `function_permissions:`. If absent, deny.
4. **Catch-all:** Any unrecognized target or operation returns `{:error, "Forbidden"}`.

#### Documented security boundaries

The README and module docs should state these PgRest application-policy limits plainly:

- `account_scoped: true` enforces `account_id` via `scope/2` and `changeset/3`. Under application policies, PgRest does not check relationship join columns (`rel!inner` with a filter on the visible side can reveal a hidden foreign-key value). Hide sensitive relationships via `relationships:` or use Postgres RLS when join-column secrecy matters.
- `PUT` / merge upserts and `DELETE` under a joined or `distinct` `scope/2` have snapshot-race limits under concurrent ownership changes (because `account_id` is non-writable and stripped on `PATCH`, ownership cannot be moved through the PgRest API itself; this applies if another code path reassigns `account_id` concurrently).
- `after_load/2` is a response transform, not an access-control boundary. Use `readable:` / `writable:` and `redact: true` to hide columns.
- In `pgrest` v0.8.0, `POST /<table>?columns=...` filters `changeset.changes` down to the listed columns, dropping the changeset-injected `account_id` (since `account_id` is non-writable) and failing closed with `23502` or `42501`. Clients inserting into `account_scoped: true` resources should omit `columns=` and pass uniform object keys on bulk inserts.

### Observability (`DebugLog` and `Telemetry`)

When `enabled: true`:

- **`GoodBase.PgRest.DebugLog.Handler`** (`@behaviour GoodBase.DebugLog.Handler`):
  - Subscribes to `[:pgrest, :request, :stop]`, `[:pgrest, :query, :stop]` (ignoring successful queries where `error_kind == nil`), and `[:pgrest, :query, :exception]` (unrescued exits/throws). `PgRest.Executor` rescues database, connection, and internal errors and reports them on `[:pgrest, :query, :stop]` with `error_kind != nil`.
  - Sets `level`: `:error` for 5xx or failed/excepted queries, `:warning` for 4xx, `:info` for 2xx/3xx.
  - Reads `account_id` from `Logger.metadata()[:pgrest_account_id]`.
  - Records `method`, `resource` (note: `"rpc"` on `/rpc/<name>` calls), `function` (the RPC name or `nil`), `status`, `error_code`, and `duration_ms` (and for failed queries, `error_kind` / `params_count` / `prepared` — never bind values, which PgRest already omits).
- **`GoodBase.PgRest.Metrics`** (registered via `GoodBaseWeb.Telemetry.register_metrics/1`):
  - `summary("pgrest.request.stop.duration", tags: [:method, :resource, :status], unit: {:native, :millisecond})`
  - `counter("pgrest.request.stop.count", tags: [:method, :resource, :status, :error_code])`
  - `summary("pgrest.query.stop.duration", tags: [:prepared], unit: {:native, :millisecond})`
  - `counter("pgrest.query.stop.count", tags: [:error_kind], keep: &(&1[:error_kind] != nil))`
  - `counter("pgrest.query.exception.count", tags: [:kind])`

### Configuration reference

Full `config :goodbase_pgrest` option surface:

```elixir
config :goodbase_pgrest,
  enabled: true,                             # default: false
  mount_path: "/rest/v1",                    # default: "/rest/v1"
  repo: GoodBase.Repo,                       # default: GoodBase.Repo
  registry: GoodBase.PgRest.Registry,        # default: GoodBase.PgRest.Registry
  auth: :api_key,                            # :api_key (default) | :rls | {PlugMod, opts}
  rate_limit_bucket: :api,                   # default: :api (atom bucket or false)
  cors_origins: nil,                         # default: nil (inherits GoodBaseWeb.ApiCors.origins/0)

  # Passed to PgRest.Registry
  otp_app: :my_app,                          # or modules: [...]
  modules: nil,
  functions: [],
  introspect: nil,
  schemas: nil,

  # Permissions for introspected functions (default: %{}, fail-closed)
  function_permissions: %{},

  # Passed to PgRest.Plug (all optional; PgRest defaults apply unless noted)
  authorization: GoodBase.PgRest.Authorization, # default: GoodBase.PgRest.Authorization (nil when auth: :rls)
  context_builder: &GoodBase.PgRestWeb.Context.build/2,
  anonymous?: &GoodBase.PgRestWeb.Context.anonymous?/2,
  max_limit: 1_000,                          # safer default than unbounded nil; nil disables
  max_embed_depth: 8,
  max_body_bytes: 8_000_000,
  max_bulk_rows: 10_000,
  require_filters_for_mutations: true,
  aggregates: false,
  plan_enabled: false,
  count_modes: [:exact, :planned, :estimated],
  tx_end: :commit,
  statement_cache: [promote_after: 3, max: 500],
  statement_timeout: "10s",
  extra_search_path: ["public"],
  write_settings: nil,
  hoisted_tx_settings: nil,
  rls: nil
```

Defaults tightened relative to bare `PgRest.Plug`:

- `max_limit: 1_000` (prevents accidental full-table JSON dumps on unpaginated reads; set `max_limit: nil` to disable).
- `statement_timeout: "10s"` (guards the shared `GoodBase.Repo` pool against expensive filter/aggregate queries; set `nil` to disable).

### Removing it

A product that does not want PgRest deletes `apps/goodbase_pgrest`, removes `config :goodbase_pgrest, ...` from `config/config.exs` (and `config/user_app.exs` if enabled), and runs `mix deps.unlock --unused` to drop `pgrest` from `mix.lock`. `apps/goodbase` and `apps/goodbase_web` compile and pass tests unchanged.

### Docs

- `app/README.md` gets a "PgRest" section: turning it on in `config/user_app.exs`, writing an account-scoped `GoodBase.PgRest.Resource` and `GoodBase.PgRest.Function`, calling it with `curl` and `@supabase/postgrest-js`, switching to RLS mode, security boundaries, and removing the app.
- Root `AGENTS.md` lists `apps/goodbase_pgrest` as an optional upstream app (default off) depending on `apps/goodbase` and `apps/goodbase_web`.
- `app/AGENTS.md` gets a short "PgRest" section documenting the wrapper rules (`GoodBase.PgRest.Resource`, `account_scoped: true`, `GoodBase.PgRest.Function`, and not mounting under `/api/v1`).

## Testing

Keep production migrations empty: create disposable test tables in `apps/goodbase_pgrest/test/support/` (or a test helper migration) with test-only schemas (for example `TestProject` and `TestTask` with `belongs_to :project` and `belongs_to :account`) and test-only permission features.

Key tests to write:

- **Default-off behavior:** With `enabled: false`, `GoodBase.PgRestWeb.Plug` passes `/rest/v1/...` through untouched and no `PgRest.Registry` process is started.
- **Startup validation:** Unknown permission in `GoodBase.PgRest.Resource`, `GoodBase.PgRest.Function`, or `function_permissions:` raises `ArgumentError` in `Policy.validate!/0`. Compile-time errors fire when an `allow:` operation lacks a permission, when `account_field:` is missing from the schema, or when `account_field:` is listed in `writable:`.
- **Authentication & PostgREST error shapes:**
  - Missing `Authorization` header returns `401` with `code: "PGRST302"` and `proxy-status: PostgREST; error=PGRST302`; invalid, revoked, or expired API key returns `401` with `code: "PGRST301"` and `www-authenticate` header.
  - Valid key whose member lost `api_keys:use` returns `403` with `code: "42501"`.
  - Valid key whose member lacks the resource permission returns `403` (not `401`) with `code: "42501"`.
  - Rate limit exceeded returns `429` with `code: "PGRST429"` and `retry-after`.
- **Key scope enforcement:**
  - Read-only key (`["api:read"]`) can `GET /rest/v1/tasks` and embed `project(name)`, and gets `403` `42501` on `POST`/`PATCH`/`DELETE`.
  - Write-only key (`["api:write"]`) can `POST /rest/v1/tasks` with `Prefer: return=minimal`, and gets `403` `42501` on `GET`, `POST` with `Prefer: return=representation`, or filtered `PATCH`/`DELETE` (write does not imply read).
- **Account isolation & anti-spoofing (the highest-risk cases):**
  - Account A's key never reads Account B's rows via root `GET`, embedded `project(tasks(*))`, `!inner` embeds, or `Prefer: count=exact`.
  - Custom `scope/2` (such as soft-delete filtering) composes with `account_scoped: true` instead of replacing it.
  - `POST` with `"account_id": account_b.id` in payload is rejected with `403` `42501` (non-writable field), and `POST` without `account_id` inserts with `account_a.id` (including when the resource defines a custom `changeset/3`).
  - `PATCH` and `DELETE` targeting an Account B row id affect 0 rows and leave Account B's row untouched.
  - `PATCH` attempting to send `"account_id": account_b.id` is rejected with `403` `42501`.
- **CORS & `OPTIONS`:**
  - Preflight `OPTIONS` from an allowed origin succeeds without `Authorization` and returns PostgREST allowed/exposed headers.
  - Non-preflight `OPTIONS /rest/v1/tasks` without `Authorization` returns `401` in `:api_key` mode (no unauthenticated schema enumeration) and `200` with `Allow` when authenticated.
- **RPC functions:**
  - Declared `GoodBase.PgRest.Function` enforces both key scope and member permission; introspected functions without `function_permissions:` entry are denied.
  - `POST /rest/v1/rpc/...` with `application/x-www-form-urlencoded` receives raw bytes before `Plug.Parsers`.
- **Observability:**
  - `DebugLog.Handler` projects `[:pgrest, :request, :stop]` with `account_id` and level derived from HTTP status, without parameter values.
- **Removal check (one-time verification, not a kept test):** Confirm `goodbase` and `goodbase_web` compile and pass checks with `apps/goodbase_pgrest` absent.

## Left to the builder

- Order of commits and how work is split across PRs/commits.
- Whether to bump `elixir: "~> 1.19"` only in `apps/goodbase_pgrest/mix.exs` or across the umbrella (check `mix.exs` and CI Elixir versions first).
- Exact `TestHelper` setup for creating/dropping the test-only `pgrest_test_*` tables and starting isolated `PgRest.Registry` instances under `async: false` tests.
- Whether `GoodBase.PgRest.Resource` exposes a `GoodBase.PgRest.Resource.account_scope/2` helper function for custom policies/resources that want to reuse the predicate manually.
