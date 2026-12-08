# Telemetry and debug log design

Date: 2026-12-02. Status: awaiting approval.

## Intent

Goodbase is a starter that products are built on. When something goes wrong in one of those products, the person operating the installation (a superadmin or developer, never an account member) needs to see what the application did: which external call failed, what it sent, what came back, which request it belonged to.

This adds two things to the upstream apps:

1. A **debug log**: selected `:telemetry` events are stored in the database and shown on a superadmin screen.
2. An **extensible metrics list**: a user app can add its own metrics and plug in a metrics reporter without editing upstream code.

The model is the debug log in the goodcases app (`/home/tbrewer/Work/goodway/goodcases/app/lib/goodcases/debug_log*`). Its writer and handler behaviour are reused in shape. Its patient-data machinery is left out.

## Goals

- A user app captures one of its own events with one line in its own `application.ex`, or with a handler module when the event deserves a deliberate shape.
- Producers emit plain `:telemetry` events and never reference the debug log.
- Capturing an event never blocks, slows noticeably, or crashes the code that emitted it.
- A superadmin can filter entries by event, level, account, correlation id and time, and read the stored payload.
- Everything a user app needs is reachable from its own code, with no edit to an upstream file (including `config/*.exs`, which upstream owns), so a rebase on upstream stays clean.

## Non-goals

- Shipping metrics out of the app. No Prometheus, StatsD or OpenTelemetry dependency is added. Only the hook for one is.
- A screen for account members, or any account-scoped access to entries.
- A UI for granting superadmin.
- Live streaming of new entries onto the screen.
- Audited reads, a separate diagnostics Repo, and owner-deletion purges (all present in goodcases).
- Capturing `Logger` output.
- A pluggable superadmin check. The flag is fixed for now.

## Anti-goals

- A debug log that becomes a dump of secrets. Generic capture must redact and bound what it stores.
- A debug log that can take the application down under load. Loss is acceptable; back-pressure on callers is not.
- A design where adding a captured event means editing `apps/goodbase` or `apps/goodbase_web`.

## Constraints

- Upstream apps stay generic and never depend on a user app (root `AGENTS.md`).
- `goodbase_web` depends on `goodbase`, never the reverse. The core never names a web module.
- pg_cron is optional and absent in local development, so nothing here may require it.
- `mix check` must pass: warnings as errors, Credo strict, Doctor (100% moduledocs), Sobelow, Dialyzer, tests.
- Primary keys are `binary_id`.

## Approaches

**A. Handler modules only.** Each captured event has a module implementing a behaviour (`events/0`, `project/3`). Every entry has a reviewed shape. Cost: a module per event, too much ceremony for quick visibility.

**B. Config only.** List event names; a default projection stores whatever the event carries. No code per event, but telemetry metadata holds structs, pids, `conn`s and tokens, so it stores things nobody meant to keep.

**C. Both, with generic capture built as a handler.** The behaviour is the core. Upstream ships a generic handler that does B's job with guard rails (JSON-safe conversion, size cap, key redaction).

**Chosen: C** (picked by the project owner). It costs little more than A and makes the common case one line.

Rejected early: capturing `Logger` output (unstructured, cannot filter by event or account) and a direct `DebugLog.record/1` call (makes every producer depend on the debug log).

## Decided by the project owner

- The reader is a superadmin or developer, not an account user.
- Superadmin is a boolean flag on `users`, set from the console or seeds.
- There is a screen at `/admin/debug-log`, built on `list`/`get` functions that also work from a console.
- Telemetry scope is the plumbing plus an extensible metrics list. No exporter.
- Approach C.
- Apps plug in by registering from code at application start, not through config files. Config files belong to upstream, and config naming a `goodbase_web` module would break boots that load only `goodbase` (`mix setup` runs seeds that way). A user-owned config file was the alternative; it is left for separate work.

Everything below is the designer's call unless it restates one of those.

## Design

### Data

Migration adds `users.superadmin` (`boolean`, `null: false`, `default: false`).

New table `debug_log_entries`:

| Column | Type | Notes |
|---|---|---|
| `id` | `binary_id` | Supplied by the handler or generated at projection time |
| `event` | `string` | Dotted event name, e.g. `my_app.stripe.request.stop` |
| `level` | `string` | `debug`, `info`, `warning` or `error`; default `info` |
| `account_id` | `binary_id`, nullable | No foreign key (see below) |
| `correlation_id` | `string`, nullable | Not unique; ties entries from one request or job together |
| `occurred_at` | `utc_datetime_usec` | When the event happened |
| `inserted_at` | `utc_datetime_usec` | When it was written |
| `data` | `map` (jsonb) | Handler-owned payload, bounded |

Indexes: `(occurred_at, id)`, `(event, occurred_at)`, `(account_id, occurred_at)`, `(correlation_id)`.

Entries live in `GoodBase.Repo`. There is no `updated_at`; entries are never changed.

`account_id` has no foreign key. An event can name an account that is not committed yet or was just deleted, and a failed constraint would lose exactly the entries around account creation and deletion. The screen shows the account's name when the row exists and the raw id otherwise. A deleted account's entries stay until retention removes them.

`GoodBase.Repo` is configured with `telemetry_prefix: [:goodbase, :repo]`. Today it emits `[:good_base, :repo, :query]`, so the `goodbase.repo.query.*` metrics already in `GoodBaseWeb.Telemetry` never fire. This fixes them and gives the self-capture guard a correct name.

### Core modules (`apps/goodbase`)

- `GoodBase.DebugLog`: the public API.
  - `list(opts)` returns entries newest first. Options: `:event`, `:level`, `:account_id`, `:correlation_id`, `:since`, `:until`, `:before` (`{occurred_at, id}` keyset cursor), `:limit` (1 to 100, default 50).
  - `get(id)` returns `{:ok, entry}` or `{:error, :not_found}`.
  - `register(opts)` adds handlers, generic captures and redacted keys (see Registration).
  - `events()` returns the stored event names of all registered handlers, for the screen's filter.
  - These take no scope. Authorisation is the web layer's job; from a console they are open.
- `GoodBase.DebugLog.Entry`: the schema. `data` is `redact: true` so it stays out of `inspect/2`.
- `GoodBase.DebugLog.Handler`: the behaviour.
  - `events/0` returns the telemetry event names to subscribe to.
  - `project(event, measurements, metadata)` returns `{:ok, projection}`, `:ignore`, or `{:error, code}` with a fixed atom code.
  - A projection is a map with required `:data` (a map) and optional `:id`, `:level`, `:account_id`, `:correlation_id`, `:occurred_at`. Missing ones default to a generated UUID, `:info`, `nil`, the process's Logger `request_id` (see below), and now.
  - `project/3` runs in the emitting process and must not touch the database or network.
- `GoodBase.DebugLog.Sanitizer`: turns any term into a bounded JSON-safe value. Used on every projection's `data`, whoever produced it.
  - Structs, pids, refs, functions and tuples become strings or lists; `Plug.Conn` and `Phoenix.LiveView.Socket` are replaced by a short placeholder, never expanded.
  - Any map or keyword key matching a redacted key (case-insensitive substring match) has its value replaced with `"[REDACTED]"`. Defaults: `password`, `secret`, `token`, `authorization`, `cookie`, `api_key`, `session`. Config adds more.
  - Strings longer than a per-value cap are truncated with a marker. Nesting beyond a depth cap is replaced with a marker. U+0000 is stripped (jsonb cannot store it).
  - If the encoded entry still exceeds `:max_bytes`, the entry is dropped with reason `:too_large`.
- `GoodBase.DebugLog.Handlers.Generic`: the built-in handler behind `register(capture: ...)`.
  - Stores `%{"measurements" => ..., "metadata" => ...}` after sanitising.
  - `account_id` comes from `metadata[:account_id]` when it is a valid UUID.
  - `correlation_id` comes from `metadata[:correlation_id]`, else the Logger `request_id`.
  - `level` is `error` for events whose last segment is `:exception` or `:error`, else `info`.
- `GoodBase.DebugLog.Writer`: one GenServer, modelled on `GC.DebugLog.Writer`.
  - On start it creates an ETS admission counter and attaches one telemetry handler per event of each registered handler, replacing stale attachments. It attaches more when `register/1` is called while it runs. On stop it detaches.
  - The telemetry callback runs in the emitting process: project, sanitise, check size, reserve one of `:capacity` slots with an atomic counter, send to the writer. It never blocks and never raises; every failure path is rescued, because telemetry detaches a handler that raises.
  - The writer inserts one entry per message with a bounded timeout, then releases the slot.
  - Losses emit `[:goodbase, :debug_log, :dropped]` (before admission; reasons `:saturated`, `:too_large`, `:invalid`, `:unavailable`, or the handler's own code) or `[:goodbase, :debug_log, :write_failed]` (after it), measurement `%{count: 1}`, metadata `%{reason: code, event: name}`.
  - The writer's inserts run with `log: false, telemetry_event: nil`-equivalent options so it does not generate Ecto events about itself. The debug log refuses to subscribe to its own events and to `[:goodbase, :repo, :query]`.
- `GoodBase.DebugLog.Retention`: a GenServer that every hour deletes entries with `occurred_at` older than the retention period, in batches. It uses an in-process timer, not pg_cron or PgFlow, so it works on every host. Two nodes running it at once is harmless. Emits `[:goodbase, :debug_log, :retention]` with `%{deleted: n}`. `run/1` is public for manual use.
- `GoodBase.DebugLog.Settings`: reads and validates the operational config (below).
- `GoodBase.DebugLog.Supervisor`: starts Writer and Retention. `GoodBase.Application` starts it after the Repo when `:enabled` is true.

Superadmin in the core:

- `GoodBase.Accounts.User` gains the `superadmin` field. No changeset used by a form casts it.
- `GoodBase.Accounts.set_superadmin(user, boolean)` is the only writer.
- `GoodBase.Accounts.Scope.superadmin?/1` returns true only for a scope whose user has the flag.
- `priv/repo/seeds.exs` makes the seeded `user@example.com` a superadmin.

### Registration

Each app declares what it wants captured in its own `Application.start/2`:

```elixir
# in the user app's application.ex
GoodBase.DebugLog.register(
  handlers: [MyApp.DebugLog.StripeHandler],
  capture: [[:my_app, :mailer, :send, :stop], [:my_app, :import, :exception]],
  redact_keys: ["ssn"]
)
```

- `register/1` may be called any number of times, by any app. Calls accumulate; registering the same handler or event twice is a no-op.
- Registrations are held outside the writer process (for example in `:persistent_term`), so a writer restart re-attaches all of them. If the writer is running, new registrations attach immediately; if the debug log is disabled or not started yet, they are stored and nothing else happens.
- `register/1` raises `ArgumentError` for a handler that does not implement the behaviour, for a malformed event name, and for an event the debug log refuses (its own events and Repo query events). A bad registration therefore fails that app's boot with a clear message.
- `redact_keys` adds to the defaults and applies to every entry. It cannot remove a default.
- `goodbase_web` registers `GoodBaseWeb.DebugLog.ExceptionHandler` this way from `GoodBaseWeb.Application`. A boot with only `goodbase` loaded has nothing registered and starts cleanly.
- Events emitted before an app registers are not captured.

### Configuration

Only operational settings remain in config, all upstream-owned:

```elixir
config :goodbase, GoodBase.DebugLog,
  enabled: true,
  retention_days: 30,
  capacity: 128,
  max_bytes: 65_536,
  timeout_ms: 2_000
```

- `retention_days` comes from `DEBUG_LOG_RETENTION_DAYS` in `config/runtime.exs` (default 30, must be a positive whole number).
- `enabled: false` in `config/test.exs`. Tests that exercise the writer start it themselves.

### Enable and disable flags

Requested by the project owner. Both features have an `enabled` flag, read once at boot. Changing one needs a restart.

| Flag | Env var | Default |
|---|---|---|
| `config :goodbase, GoodBase.DebugLog, enabled:` | `DEBUG_LOG_ENABLED` | `true` (`false` in test) |
| `config :goodbase_web, GoodBaseWeb.Telemetry, enabled:` | `TELEMETRY_ENABLED` | `true` |

`config/runtime.exs` reads each env var when it is set and accepts only `true` or `false`; any other value raises at boot. Both are added to `.env.sample`. The test default for the debug log lives in `config/test.exs` and the env var overrides it.

With the **debug log disabled**:

- The supervisor is not started: no writer, no telemetry handlers attached, no retention runs. Capture costs nothing.
- `register/1` still validates and stores, so app startup code is the same either way.
- `list/1` and `get/1` still work on entries stored earlier. The screen stays reachable for superadmins and shows a notice that capture is off. Old entries are not pruned while it is off.

With **telemetry disabled**:

- `GoodBaseWeb.Telemetry` starts no poller, so the periodic VM measurements stop.
- `metrics/0` returns an empty list, so LiveDashboard charts nothing and a user app's reporter given that list reports nothing. `register_metrics/1` still accepts registrations.
- Code still emits `:telemetry` events. They cannot be switched off (libraries emit them too) and cost almost nothing with no handler attached.
- The debug log is independent: it subscribes to events directly, so it keeps capturing unless its own flag is off.

### Web (`apps/goodbase_web`)

- `GoodBaseWeb.DebugLog.ExceptionHandler`: the one built-in handler, so the screen is useful before a user app adds anything.
  - Events: `[:phoenix, :router_dispatch, :exception]` and the LiveView `:exception` events for `mount`, `handle_params` and `handle_event` (LiveView and LiveComponent).
  - Skips exceptions whose `Plug.Exception.status/1` is below 500 (404s and the like).
  - Stores: kind, exception module, message, formatted stacktrace (bounded), HTTP method and route pattern or LiveView module and event name, and the current user id. No params, query string, headers or assigns.
  - `account_id` from the `current_account` assign when present. Level `error`.
- `GoodBaseWeb.UserAuth` gains a `require_superadmin` plug and an `on_mount(:require_superadmin, ...)` hook. A signed-in user without the flag gets a 404, not a redirect, so the route's existence is not revealed. A signed-out user goes to the login page as usual.
- Routes, in a new `live_session :admin` using the plain app layout (the dashboard layout needs a current account and does not fit):
  - `live "/admin/debug-log", Admin.DebugLogLive.Index`
  - `live "/admin/debug-log/:id", Admin.DebugLogLive.Show`
- Index screen: filters live in the URL query string, so a filtered view can be shared. Entries render with a LiveView stream and a "Load more" button using the keyset cursor.

  ```
  Debug log
  Event [ all            v]  Level [ all v]  Account [__________]
  Correlation [__________]   From [________]  To [________]   [Filter] [Clear]

  Time (UTC)            Level   Event                          Account      Correlation
  2026-12-02 14:03:11   error   phoenix.router_dispatch.exc…   Acme Corp    F8kq…
  2026-12-02 14:02:58   info    my_app.stripe.request.stop     Acme Corp    F8kq…
  2026-12-02 13:59:40   info    my_app.mailer.send.stop        —            —
                                [ Load more ]
  ```

- Show screen: the envelope fields, then `data` as pretty-printed JSON. The correlation id links to the index filtered by it; the account links to the index filtered by it.
- A "Debug log" link appears in the user menu only for superadmins.

### Metrics

`GoodBaseWeb.Telemetry` stays where it is and gains a registration call, used the same way as the debug log's:

```elixir
# in the user app's application.ex
GoodBaseWeb.Telemetry.register_metrics(MyApp.Metrics)
```

- `MyApp.Metrics` exports `metrics/0`, a list of `Telemetry.Metrics` definitions.
- `GoodBaseWeb.Telemetry.metrics/0` returns upstream's own list plus every registered module's. LiveDashboard calls it when the page renders, so registered metrics appear there with no further wiring.
- Upstream starts no reporter. A user app that wants one starts it in its own supervision tree, after registering, with `metrics: GoodBaseWeb.Telemetry.metrics()`. Its own periodic measurements run in its own `:telemetry_poller`.
- Upstream's own list gains counters for `goodbase.debug_log.dropped.count` and `goodbase.debug_log.write_failed.count` (tagged by `reason`) and a sum for `goodbase.debug_log.retention.deleted`.

### Correlation

The telemetry callback runs in the emitting process, so it can read `Logger.metadata()[:request_id]`, which Phoenix sets for every request. That is the default `correlation_id`, which means every entry produced during one web request shares an id with no work from producers. Phoenix sets `request_id` only in the HTTP request process, and a connected LiveView runs in its own process. So `GoodBaseWeb.CorrelationHook`, an `on_mount` hook added to the `live_view` macro in `GoodBaseWeb` beside the Sentry hook, sets a fresh `request_id` in Logger metadata once per connected socket when none is set. Everything one LiveView session emits then shares an id. A user app's own web module adds the same hook to get the same behaviour.

A background job gets the same effect by setting `Logger.metadata(request_id: ...)` or by putting `:correlation_id` in event metadata.

### Conventions for producers

Added as a short section to `app/AGENTS.md`:

- Name events `[:app, :context, :thing, :start | :stop | :exception]`.
- Put `account_id` in metadata when it is known.
- Keep secrets out of metadata even though generic capture redacts by key; redaction is a net, not a licence.
- Never call the debug log from producing code.

## Testing

- Sanitizer: each conversion, redaction, truncation, depth cap, and the too-large drop.
- Writer: an entry is stored; a raising or erroring handler drops and counts without detaching; saturation drops and counts; restart reattaches each event once.
- Generic handler: account and correlation extraction, level inference.
- Retention: old entries deleted, recent ones kept.
- Registration: calls accumulate and are idempotent; a bad handler or refused event raises; registrations survive a writer restart; registering while the writer runs attaches at once.
- Web: non-superadmin gets 404, signed-out user is redirected to login, superadmin sees entries; each filter narrows the list; "Load more" pages; the exception handler stores a 500 and skips a 404.
- Metrics: a registered module's metrics are included in `metrics/0`.
- Flags: with the debug log disabled nothing is attached and `register/1` still succeeds; with telemetry disabled `metrics/0` is empty and no poller runs; a malformed env value raises.

## Left to the builder

- Exact caps inside the sanitizer (per-string length, depth, list length), within `:max_bytes`.
- Retention batch size and how the hourly timer is jittered.
- How writer tests share the Ecto sandbox with the writer process.
- Markup and styling of the two screens, following the existing components in `core_components.ex` and the sketch above.
- Module file layout under `lib/goodbase/debug_log/` and `lib/goodbase_web/live/admin/`.
