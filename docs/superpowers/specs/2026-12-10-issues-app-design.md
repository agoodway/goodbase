# Issues app design

Date: 2026-12-10. Status: implemented (Phase 1 and Phase 2).

## Intent

GoodIssuesReporter (`agoodway/goodissues_reporter`) is currently a separate Elixir library that forwards `error_tracker` events, browser errors, OpenTelemetry trace IDs, system/network incidents, heartbeat pings, and cloud IP range blocks to GoodIssues (`agoodway/goodissues`). GoodBase currently ships Sentry (`sentry` + `Sentry.PlugContext` + `Sentry.LiveViewHook`) alongside its own `/admin/debug-log`.

Bring error capture, local error storage, and the reporter agent into GoodBase as an optional fourth upstream app, `apps/goodbase_issues`, replacing Sentry and retiring `goodissues_reporter` as an external package. Every GoodBase installation gets grouped local error tracking under `/admin/errors` with zero external services, and setting GoodIssues Cloud credentials upgrades it to off-box persistence, multi-app triage, and cloud monitoring.

## Boundary: GoodBase vs GoodIssues Cloud

The dividing line is **failure independence and fleet scope**: anything that must keep working when the app or its database is down, or that spans multiple products, stays in GoodIssues Cloud. Anything that runs inside the BEAM, sits in the HTTP pipeline, or gives a superadmin local visibility lives in `apps/goodbase_issues`.

| Capability | Home | Reason |
|---|---|---|
| Server & browser error capture, fingerprinting, local `/admin/errors` UI | `apps/goodbase_issues` | Immediate local value with zero external setup; matches cloud payload 1:1 |
| Off-box error forwarding & multi-app triage / CLI (`goodissues_cli`) | GoodIssues Cloud (fed by `apps/goodbase_issues`) | Survives local Postgres outages; central inbox across apps |
| Local probes (`SystemMonitor`, `NetworkScanner`, `HeartbeatMonitor.Watcher`) | `apps/goodbase_issues` | Must run inside the host BEAM/OS; emits incidents and pings to cloud |
| Edge plugs (`BrowserErrorRouter`, `Plug.CloudIPBlocker`, `HealthRouter`) | `apps/goodbase_issues` | Runs in `goodbase_web`'s HTTP pipeline; reuses `GoodBaseWeb.ClientIP` |
| OTel auto-instrumentation & `trace_id` injection | `apps/goodbase_issues` | Lightweight SDK glue for Phoenix, LiveView, and `[:goodbase, :repo]` |
| Uptime checks (`monitoring/check*`) | GoodIssues Cloud | Must probe from outside the app's network |
| Heartbeat receivers & missed-deadline alerts (`monitoring/heartbeat*`) | GoodIssues Cloud | An app cannot alert when it stopped pinging |
| External alerting (Telegram, webhooks, Linear, email escalation) | GoodIssues Cloud | Must fire out-of-band when the app is down |
| OTel span/metric storage & retention | GoodIssues Cloud | High write volume; keep off product Postgres |
| Cloud IP range upstream sync & snapshot API (`cloud_ip_ranges`) | GoodIssues Cloud | Sync ~63k CIDRs once centrally rather than in every product DB |
| Manual bug/feature issue tracker (`Tracking.Issue`) | GoodIssues Cloud | Multi-app workflow; not every GoodBase product needs an issue tracker |

## Goals

- Every GoodBase app captures server exceptions (Phoenix, LiveView, PgFlow jobs, Logger crashes), browser JavaScript errors, and manual reports, groups them by SHA-256 fingerprint in local Postgres, and displays them to superadmins at `/admin/errors`.
- When GoodIssues Cloud credentials (`GOODISSUES_API_URL`, `GOODISSUES_API_KEY`, `GOODISSUES_PROJECT_ID`) are configured, the same normalized error payload is forwarded externally via `goodissues_ex` independently of the local DB write.
- Drop `error_tracker` and `sentry` completely: `apps/goodbase_issues` owns capture directly.
- Port the remaining `goodissues_reporter` agent capabilities (`SystemMonitor`, `NetworkScanner`, `HeartbeatMonitor`, `Otel` auto-instrumentation, `CloudIPBlocker`, `HealthRouter`) into `apps/goodbase_issues` in Phase 2.
- Keep `apps/goodbase_issues` strictly optional: `apps/goodbase` and `apps/goodbase_web` never depend on or name any `GoodBase.Issues` module. Deleting `apps/goodbase_issues` and its config lines compiles cleanly.
- Deliver in two independent phases so Phase 1 ships usable local + cloud error tracking without waiting on OTel, `iptrie`, or `:os_mon`.

## Non-goals

- Uptime check execution, heartbeat deadline tracking, external alert channels, OTel span storage, cloud IP upstream importing, or manual issue tracking inside GoodBase.
- Account-scoped (non-superadmin) error screens. Like `/admin/debug-log`, `/admin/errors` is for installation operators.
- Source map uploading or de-obfuscation for browser stacktraces.
- Storing `SystemMonitor` or `NetworkScanner` incidents locally when GoodIssues Cloud is not configured (those are Phase 2 cloud-reporting probes).
- Keeping Sentry alongside GoodBase Issues.

## Anti-goals

- `apps/goodbase` or `apps/goodbase_web` depending on `:goodbase_issues` or referencing its modules.
- `apps/goodbase_issues` occupying the user app's `:browser_router` config slot.
- Error storms blocking request/LiveView processes, exhausting DB connections, or causing recursive crash loops.
- Raw inline `<script>` tags or `Phoenix.HTML.raw/1` in templates for browser error reporting.
- Leaking secrets, OAuth tokens, passwords, or URL query strings into stored or forwarded error payloads.

## Constraints

- Upstream apps (`apps/goodbase`, `apps/goodbase_web`, `apps/goodbase_routines`, `apps/goodbase_issues`) stay generic; product code lives in a user app (`AGENTS.md`).
- Primary keys are `binary_id`. Migrations live in `apps/goodbase_issues/priv/repo/migrations` with `config :goodbase_issues, ecto_repos: [GoodBase.Repo]`, which root `mix ecto.migrate` and `GoodBase.Release.migrate/0` already discover.
- GoodIssues Cloud API calls go through `goodissues_ex` (Elixir `~> 1.19`; this repo runs on Elixir 1.19 / OTP 27).
- `/admin/errors` follows `DESIGN.md`, renders inside `<Layouts.admin>`, and uses `LiveFilter` for filtering.
- `mix check` must pass: warnings as errors, Credo strict, Doctor, Sobelow, Dialyzer, and tests.
- Follow `app/AGENTS.md` (including no inline `<script>` tags and `GoodBaseWeb.ClientIP` for proxy-aware IP resolution).

## Decided by the project owner

- Own error capture and local storage directly in `apps/goodbase_issues` (no `error_tracker` dependency).
- Keep errors both locally (working without cloud opt-in) and externally in GoodIssues Cloud (when configured).
- Keep uptime checks, heartbeats, external alerting, OTel storage, cloud IP sync, and multi-app triage in GoodIssues Cloud.
- Drop `sentry` from `goodbase` and `goodbase_web`.
- Use `goodissues_ex` as the GoodIssues Cloud API client.
- Deliver in two phases: Phase 1 (hooks, drop Sentry, local + cloud errors & `/admin/errors`), Phase 2 (monitors, OTel, Cloud IP blocker, health endpoint).

---

## Core changes to `apps/goodbase` and `apps/goodbase_web`

Every change in the core upstream apps is generic (or removes Sentry) and never names `:goodbase_issues`.

### 1. Remove Sentry

- Remove `{:sentry, "~> 12.0"}` from `apps/goodbase/mix.exs` and `apps/goodbase_web/mix.exs`, and run `mix deps.unlock --unused`.
- Remove `plug Sentry.PlugContext, ...` from `GoodBaseWeb.Endpoint`, `on_mount Sentry.LiveViewHook` from `GoodBaseWeb.live_view/0`, and delete `GoodBaseWeb.SentryScrubber` + its test.
- Remove `config :sentry`, the `:sentry_handler` entry from `config :goodbase, :logger`, the `SENTRY_DSN` block from `config/runtime.exs`, and `SENTRY_DSN` from `.env.sample`.
- Keep `config :phoenix, :filter_parameters, ["password", "secret", "token", "code"]` as the single source of truth for request parameter scrubbing (now consumed by `GoodBase.Issues`).
- Keep `Logger.add_handlers(:goodbase)` in `GoodBase.Application.start/2` only if `:goodbase, :logger` remains useful as a generic hook; otherwise remove it and let `apps/goodbase_issues` attach its own `:logger` handler cleanly in its supervision tree (so deleting the app leaves no stale handler config).

### 2. Generic `goodbase_web` extension hooks

Three small, reusable hooks keep `goodbase_web` decoupled from both optional upstream apps and user apps:

1. **Multiple browser routers (`GoodBaseWeb.BrowserRouter`)**
   - Keep `config :goodbase_web, :browser_router, MyAppWeb.Router` unchanged for the user app.
   - Add `config :goodbase_web, :extra_browser_routers, [...]` (a keyword list of `key: RouterModule`, where `key: false` disables an entry, matching `:admin_nav` and `:dashboard_top_bar`).
   - In `GoodBaseWeb.BrowserRouter.call/2`, check routers in order (user `:browser_router` first, then enabled `:extra_browser_routers` whose module is loaded) using `Phoenix.Router.route_info(router, conn.method, path, conn.host)` so only the matching router handles the request; raise `Phoenix.Router.NoRouteError` if none match.
   - `apps/goodbase_issues` mounts `/admin/errors` in its own router (`use GoodBaseWeb.BrowserRouter`, `admin_scope GoodBase.IssuesWeb.Admin do ... end`) and registers under `:extra_browser_routers`, leaving `:browser_router` completely free for the user app.

2. **Configurable pre-parser endpoint plugs (`GoodBaseWeb.Plugs.EndpointPlugs`)**
   - Place a single thin plug `plug GoodBaseWeb.Plugs.EndpointPlugs` in `GoodBaseWeb.Endpoint` immediately before `Plug.Parsers` (after `Plug.RequestId`, `GoodBaseWeb.AuditRequestInfo`, and `Plug.Telemetry`).
   - Reads `config :goodbase_web, :pre_parser_plugs, []` (keyword list of `key: {PlugModule, opts}` or `key: false`). Runs each enabled, loaded plug in order and stops if a plug halts `conn`.
   - Lets `apps/goodbase_issues` (or a user app) mount raw-body plugs (`BrowserErrorRouter`), static assets (`Plug.Static` for `reporter.js`), early blockers (`Plug.CloudIPBlocker`), and health endpoints (`HealthRouter`) without editing `GoodBaseWeb.Endpoint`.

3. **Root `<head>` components (`Layouts.root_head/1`)**
   - Same idiom as `Layouts.top_bar_widgets/1`: `config :goodbase_web, :root_head, key: {Module, :function}` (with `key: false` to disable, skipping unloaded modules).
   - Rendered inside `<head>` in `root.html.heex`, receiving `current_scope` and `current_account` (nil when absent).
   - Allows `apps/goodbase_issues` to emit `<meta name="goodissues-reporter" content={...} />` and `<script defer src="/gi/js/reporter.js"></script>` with zero inline JavaScript and no `Phoenix.HTML.raw/1`.

---

## Phase 1: `apps/goodbase_issues` — Local + cloud error tracking

### App structure and dependencies

- Directory: `app/apps/goodbase_issues`
- OTP app: `:goodbase_issues`, module prefix: `GoodBase.Issues` (web/LiveView modules under `GoodBase.IssuesWeb`)
- `application/0`: `mod: {GoodBase.Issues.Application, []}`, `extra_applications: [:logger]`
- `deps/0` (Phase 1):
  - `{:goodbase, in_umbrella: true}`
  - `{:goodbase_web, in_umbrella: true}` (for `Layouts.admin`, `LiveFilter`, `BrowserRouter`, `ClientIP`, and `GoodBaseWeb` components)
  - `{:goodissues_ex, github: "agoodway/goodissues_ex", ref: "<pinned-sha>"}`
  - `{:bypass, "~> 2.1", only: :test}` (or `Req.Test` / `Mimic` — left to the builder)
- `config/config.exs`: `config :goodbase_issues, ecto_repos: [GoodBase.Repo]`

Because `:goodbase_issues` depends on `:goodbase` and `:goodbase_web`, it starts after both `GoodBase.Repo` and `GoodBaseWeb.Endpoint` are loaded, while neither core app knows `:goodbase_issues` exists.

### Data model

Two tables in `apps/goodbase_issues/priv/repo/migrations/`:

**`issues_errors`**

| Column | Type | Notes |
|---|---|---|
| `id` | `binary_id` | PK |
| `fingerprint` | `string` (64) | Unique index; SHA-256 hex matching GoodIssues Cloud |
| `source` | `string` | `"server"` or `"browser"` |
| `kind` | `string` | Exception module (e.g. `"RuntimeError"`) or `"javascript_uncaught"` / `"javascript_unhandledrejection"` / `"exit"` / `"throw"` / `"message"` |
| `reason` | `text` | Latest normalized message (capped at 1024 chars) |
| `source_line` | `string` | `"file:line"` or `"-"` |
| `source_function` | `string` | `"Module.fun/arity"`, `"(browser)"`, or `"-"` |
| `status` | `string` | `"unresolved"` or `"resolved"` (default `"unresolved"`) |
| `muted` | `boolean` | Default `false`. Muted errors still record occurrences locally (or skip reopening—specifically, a muted resolved error stays resolved and muted errors are not forwarded to cloud if configured) |
| `occurrence_count` | `integer` | Denormalized counter incremented on each occurrence for fast index sorting/display |
| `first_occurrence_at` | `utc_datetime_usec` | Timestamp of first seen occurrence |
| `last_occurrence_at` | `utc_datetime_usec` | Indexed; updated on every occurrence |
| `inserted_at`, `updated_at` | `utc_datetime_usec` | Standard timestamps |

**`issues_occurrences`**

| Column | Type | Notes |
|---|---|---|
| `id` | `binary_id` | PK |
| `error_id` | `binary_id` | FK -> `issues_errors.id`, `on_delete: :delete_all`, indexed |
| `reason` | `text` | Specific occurrence message |
| `stacktrace` | `map` (JSONB) | `%{"lines" => [...]}` in the exact GoodIssues frame shape (`application`, `module`, `function`, `arity`, `file`, `line` for server; string lines for browser) |
| `context` | `map` (JSONB) | Scrubbed request/LiveView/job/browser metadata (capped at 50 keys, depth 4) |
| `breadcrumbs` | `{:array, :string}` | Default `[]`, capped at 100 |
| `correlation_id` | `string` | `request_id` from Logger metadata / request header; links directly to `/admin/debug-log` |
| `trace_id` | `string` | 32-char lowercase hex OTel trace ID when active, else `nil` |
| `account_id` | `binary_id` | Nullable (no FK so deleting an account does not fail or cascade) |
| `user_id` | `binary_id` | Nullable (no FK) |
| `inserted_at` | `utc_datetime_usec` | Immutable (`updated_at: false`), indexed for retention pruning |

Keeping `stacktrace` as JSONB on `issues_occurrences` avoids a third high-cardinality `stacktrace_lines` table in the product database while remaining wire-compatible with GoodIssues Cloud's `%{lines: [...]}` payload.

### Capture sources

All sources normalize into one `%GoodBase.Issues.Event{}` struct before dispatch:

1. **Phoenix & LiveView telemetry (`GoodBase.Issues.TelemetryCapture`)**
   - Subscribes to the same 5 exception events as `GoodBaseWeb.DebugLog.ExceptionHandler`:
     - `[:phoenix, :router_dispatch, :exception]`
     - `[:phoenix, :live_view, :mount, :exception]`
     - `[:phoenix, :live_view, :handle_params, :exception]`
     - `[:phoenix, :live_view, :handle_event, :exception]`
     - `[:phoenix, :live_component, :handle_event, :exception]`
   - Unwraps `Plug.Conn.WrapperError`, skips client errors (`Plug.Exception.status(reason) < 500`), strips arguments from stacktrace frames (keeps arity only), extracts `user_id`, `account_id`, HTTP method/route or LiveView module/event, and `Logger.metadata()[:request_id]`.
   - Marks the emitting process (or stamps a short-lived dedup key) so the Erlang `:logger` handler does not report the exact same Bandit/Cowboy/LiveView crash report a second time.

2. **PgFlow job/flow exceptions**
   - Subscribes to PgFlow's task/job exception telemetry event (verify exact event name in `deps/pgflow` during implementation) so background job failures are captured with job module, run ID, and correlation ID.

3. **Erlang `:logger` handler (`GoodBase.Issues.LoggerHandler`)**
   - Installed dynamically by `GoodBase.Issues.Application` (and removed on stop) so crashes outside Phoenix/LiveView (GenServers, Tasks, supervisors, `Logger.error` crash reports with `:crash_reason`) are still captured.
   - Ignores events originating from `GoodBase.Issues` itself to prevent recursive crash loops, and skips crashes already captured by `TelemetryCapture`.

4. **Browser JavaScript errors (`GoodBase.Issues.BrowserErrorRouter` + `priv/static/js/reporter.js`)**
   - Mounted via `:pre_parser_plugs` at `/gi/errors` (`POST /gi/errors/report`) and `Plug.Static` at `/gi/js`.
   - Retains `goodissues_reporter`'s hardening: requires JSON content-type and `Sec-Fetch-Site: same-origin | same-site`, caps body at 64 KB with 1s read timeout, always answers beacon-safe `200 {"status":"ok"}`, strips URL query strings/fragments/credentials, caps stack lines and context depth, and resolves client IP via `GoodBaseWeb.ClientIP.resolve/1`.
   - `reporter.js` auto-initializes on load by reading `<meta name="goodissues-reporter" content="...">` emitted by the `:root_head` component (endpoint, optional release, optional user/account IDs), and still exposes `window.GoodIssuesReporter.capture/1` for manual frontend reports. Zero inline `<script>` tags.

5. **Manual API (`GoodBase.Issues.report/3`, `report_message/2`)**
   - Lets user apps or upstream code explicitly report caught exceptions or messages with extra context.

### Fingerprinting and scrubbing

- **Fingerprint:** 64-character lowercase SHA-256 hex digest:
  - Server errors: hash of `kind`, `source_function` (top in-app frame when available, else top frame), and `source_line`.
  - Browser errors: port `GoodIssuesReporter.BrowserErrorMapper`'s fingerprinting logic directly so browser errors dedup identically locally and in GoodIssues Cloud.
- **Scrubbing:** Combines `:phoenix, :filter_parameters` (`["password", "secret", "token", "code"]`), `goodissues_reporter`'s built-in sensitive keys (`authorization`, `cookie`, `passwd`, `api_key`, `api-key`, `access_token`, `refresh_token`), and optional `:goodbase_issues, :filter_parameters`. Matches case-insensitively on substrings (matching `GoodBase.DebugLog.Sanitizer`) and replaces values with `"[FILTERED]"`.

### Bounded async fan-out (local + cloud)

`GoodBase.Issues.Dispatcher` owns an ETS admission table (same non-blocking pattern as `GoodBase.DebugLog.Writer`) and routes every normalized event to two independent sinks:

1. **Local writer (`GoodBase.Issues.LocalWriter`, GenServer)**
   - Runs when `local_enabled` is `true` (default `true` in dev/prod, `false` in test unless started in a test).
   - Admission cap (`local_capacity`, default 128). Excess events are dropped and emit `[:goodbase_issues, :local, :dropped]` telemetry—never queued without bound.
   - Inside a transaction with `pg_advisory_xact_lock(hashtext(fingerprint))` (matching `GI.Tracking.dedup_with_lock`), upserts `issues_errors` (incrementing `occurrence_count`, updating `last_occurrence_at`, and reopening `resolved -> unresolved` unless `muted: true`) and inserts `issues_occurrences` with `log: false, telemetry_event: nil` and a bounded timeout (`2_000ms`).

2. **Cloud forwarder (`GoodBase.Issues.CloudForwarder` via `GoodBase.Issues.TaskSupervisor`)**
   - Runs when `cloud_enabled` is `true` **and** `api_url`, `api_key`, and `project_id` are all present (set from `GOODISSUES_API_URL`, `GOODISSUES_API_KEY`, `GOODISSUES_PROJECT_ID` in `runtime.exs`).
   - Independent admission cap (`cloud_max_in_flight`, default 10) and independent execution from `LocalWriter`: if Postgres is down or `LocalWriter` fails, the cloud forwarder still runs.
   - Maps `%GoodBase.Issues.Event{}` to the `GoodissuesEx.create_error/2` payload (`project_id`, `kind`, `reason`, `source_line`, `source_function`, `fingerprint`, `context`, `breadcrumbs`, `stacktrace`, optional `trace_id`).
   - Supports `async: false` for deterministic tests.

### Retention

`GoodBase.Issues.Retention` (GenServer, modeled directly on `GoodBase.DebugLog.Retention`):
- Runs hourly with jitter (no `pg_cron` or PgFlow dependency).
- Deletes `issues_occurrences` older than `retention_days` (default `30`, configurable via `ISSUES_RETENTION_DAYS`), then deletes `issues_errors` whose `last_occurrence_at` is older than `retention_days` and that have no remaining occurrences.
- Exposes `Retention.run/1` for manual console runs and tests.

### Admin UI (`/admin/errors`)

Superadmins only, mounted via `GoodBase.IssuesWeb.Router` (`admin_scope`) and listed in `:admin_nav` as `errors: [label: "Errors", path: "/admin/errors"]`:

- **`GoodBase.IssuesWeb.Admin.ErrorsLive.Index`** (`/admin/errors`)
  - `<Layouts.admin flash={@flash} current_scope={@current_scope} title="Errors" active={:errors}>`
  - `LiveFilter` bar: `status` (default `unresolved`), `source` (`server` / `browser`), `kind`, `muted`, `from` / `to` (`last_occurrence_at`), plus text search on reason/source.
  - Table showing kind + truncated reason, source badge (`server` / `browser`), `source_function` / `source_line`, occurrence count, last seen, status badge, and quick Resolve / Reopen / Mute buttons.
  - Header status strip showing local storage status and whether GoodIssues Cloud forwarding is connected (without exposing secrets).

- **`GoodBase.IssuesWeb.Admin.ErrorsLive.Show`** (`/admin/errors/:id`)
  - Header with kind, full reason, fingerprint, status badge, occurrence count, first/last seen, and Resolve / Reopen / Mute / Delete actions.
  - Occurrence switcher (newest first, paginated) showing:
    - Formatted stacktrace frames (highlighting in-app frames).
    - Scrubbed context map and breadcrumbs.
    - Direct link to `/admin/debug-log?correlation=eq.<correlation_id>` when `correlation_id` is present, plus `trace_id` / `account_id` / `user_id` metadata.

### Configuration (Phase 1)

```elixir
# config/config.exs
config :goodbase_issues,
  ecto_repos: [GoodBase.Repo],
  local_enabled: true,
  browser_enabled: true,
  retention_days: 30,
  local_capacity: 128,
  cloud_enabled: true,
  async: true

config :goodbase_web, :admin_nav,
  errors: [label: "Errors", path: "/admin/errors"]

config :goodbase_web, :extra_browser_routers,
  issues: GoodBase.IssuesWeb.Router

config :goodbase_web, :pre_parser_plugs,
  issues_static: {GoodBase.IssuesWeb.Plugs.Static, []},
  issues_browser_errors: {GoodBase.IssuesWeb.Plugs.BrowserErrorForward, []}

config :goodbase_web, :root_head,
  issues_browser_reporter: {GoodBase.IssuesWeb.Components, :browser_reporter_meta}
```

```elixir
# config/runtime.exs (non-test)
# GoodIssues Cloud (optional). Local /admin/errors works without these.
config :goodbase_issues,
  api_url: env_value.("GOODISSUES_API_URL"),
  api_key: env_value.("GOODISSUES_API_KEY"),
  project_id: env_value.("GOODISSUES_PROJECT_ID")
```

In `config/test.exs`, `local_enabled: false`, `cloud_enabled: false`, and `browser_enabled: false` by default (matching `GoodBase.DebugLog`), with tests starting or configuring what they exercise.

### Removing `apps/goodbase_issues`

Delete `apps/goodbase_issues`, remove its config lines in `config.exs`, `test.exs`, and `runtime.exs`, and run `mix deps.unlock --unused` (dropping `goodissues_ex` and, after Phase 2, OTel and `iptrie`). `goodbase` and `goodbase_web` compile and pass tests unchanged.

---

## Phase 2: Port remaining `goodissues_reporter` capabilities

Once Phase 1 is merged and verified, port the remaining modules from `agoodway/goodissues_reporter` into `apps/goodbase_issues`, keeping every extra dependency isolated in `apps/goodbase_issues/mix.exs`:

| Ported module (from `GoodIssuesReporter.*`) | New module (`GoodBase.Issues.*`) | Notes & GoodBase improvements |
|---|---|---|
| `IncidentReporter` | `GoodBase.Issues.IncidentReporter` | Shared async incident create/resolve via `GoodissuesEx` + `TaskSupervisor` |
| `SystemMonitor` (+ `Collectors`, `Config`) | `GoodBase.Issues.SystemMonitor` | BEAM + `:os_mon` metrics -> GoodIssues Cloud incidents (off by default, requires cloud config) |
| `NetworkScanner` (+ `Config`) | `GoodBase.Issues.NetworkScanner` | Loopback TCP port scan (`:deny` / `:allow`) -> GoodIssues Cloud incidents (off by default) |
| `HeartbeatMonitor.*` | `GoodBase.Issues.HeartbeatMonitor.*` | Process health checks -> `GoodissuesEx.ping_heartbeat_ping` (off by default) |
| `Otel.{Config,Setup,TraceId}` | `GoodBase.Issues.Otel.*` | Defaults `ecto_repo_prefix: [:goodbase, :repo]`; automatically populates `trace_id` in both local occurrences and cloud error/incident payloads. Host app still configures `:opentelemetry` exporter in `runtime.exs`. |
| `CloudIPBlocker.*` + `Plug.CloudIPBlocker` | `GoodBase.Issues.CloudIPBlocker.*` + `GoodBase.IssuesWeb.Plugs.CloudIPBlocker` | Uses `GoodBaseWeb.ClientIP.resolve/1` instead of requiring external `RemoteIp`; mounts cleanly via `:pre_parser_plugs`. Keeps `:persistent_term` `Iptrie` + `:global` leader + `:erpc` cluster broadcast. |
| `HealthRouter` | `GoodBase.IssuesWeb.HealthRouter` | `GET /gi/health` mounted via `:pre_parser_plugs` (off by default or gated behind internal routing, same security guidance as before). |

Phase 2 dependencies added only to `apps/goodbase_issues/mix.exs`:
- `{:iptrie, "~> 0.10"}`
- `{:opentelemetry_api, "~> 1.5"}`, `{:opentelemetry, "~> 1.7"}`, `{:opentelemetry_exporter, "~> 1.10"}`, `{:opentelemetry_phoenix, "~> 1.2"}`, `{:opentelemetry_ecto, "~> 1.2"}`, `{:opentelemetry_liveview, "~> 1.0.0-rc.4 or ~> 1.0"}`
- `:os_mon` in `extra_applications` (or started lazily by `SystemMonitor` as today).

---

## Testing

### Phase 1
- **Core hooks:**
  - `BrowserRouter` dispatches to user `:browser_router` and `:extra_browser_routers` cleanly without clobbering the user router; user routes take precedence.
  - `EndpointPlugs` runs enabled plugs in order, stops on `halt/1`, and skips `false` / unloaded plugs.
  - `Layouts.root_head/1` renders configured components and skips `false` / unloaded ones.
- **Capture & dedup:**
  - Unhandled Phoenix controller error (500) and LiveView `handle_event` crash produce one grouped `issues_errors` row and one `issues_occurrences` row (not duplicated by `LoggerHandler`).
  - 404 / `< 500` `Plug.Exception` errors are ignored.
  - Crashed GenServer/Task outside Phoenix is captured by `LoggerHandler`.
  - Same error twice increments `occurrence_count` on one error row; resolved error reopens on new occurrence; muted resolved error stays resolved.
  - Sensitive params (`password`, `token`, `secret`, `code`, `authorization`, `cookie`) and stacktrace call arguments are scrubbed before storage and before cloud forwarding.
  - Browser `POST /gi/errors/report` stores locally and forwards to cloud; rejects cross-site / missing `Sec-Fetch-Site` / oversized bodies with beacon-safe `200` and no stored row.
- **Cloud fan-out & fault isolation:**
  - With cloud config set, verified via Bypass/mock that `GoodissuesEx.create_error/2` receives the expected payload; with cloud config unset, local storage still works with zero HTTP calls.
  - When `LocalWriter` is disabled or fails, cloud forwarding still delivers.
- **Retention & UI:**
  - `Retention.run/1` prunes expired occurrences and orphaned expired errors while preserving recent ones.
  - `/admin/errors` and `/admin/errors/:id` enforce superadmin access (404 for non-superadmins), filter via `LiveFilter`, resolve/reopen/mute, and link to `/admin/debug-log?correlation=eq.<id>`.
- **Removability check (manual, not a kept test):**
  - Temporarily remove `apps/goodbase_issues` and its config lines, run `mix compile --warnings-as-errors && mix test` on `goodbase` and `goodbase_web` — must pass.

### Phase 2
- Port the full `goodissues_reporter` test suite for `SystemMonitor`, `NetworkScanner`, `HeartbeatMonitor`, `Otel`, `CloudIPBlocker` (+ `GoodBaseWeb.ClientIP` proxy header tests), and `HealthRouter`.

## Left to the builder

- Exact PgFlow exception telemetry event shape (inspect `deps/pgflow` before wiring).
- Whether `GoodBaseWeb.DebugLog.ExceptionHandler` stays registered in `GoodBaseWeb.Application` alongside `GoodBase.Issues` (useful for seeing the exception inline in the correlation timeline) or is made configurable.
- Exact commit split for Phase 1 (recommended: 1. remove Sentry, 2. generic `goodbase_web` hooks, 3. `apps/goodbase_issues` schemas/capture/dispatcher/retention, 4. browser error endpoint + `reporter.js`, 5. `/admin/errors` LiveViews + docs).
- Updating `app/README.md`, root `AGENTS.md`, `app/AGENTS.md`, and `.env.sample`.
