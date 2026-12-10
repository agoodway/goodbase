# Webhooks app design

## Intent

Every product built on goodbase eventually needs to tell other systems that something happened in an account: an order was paid, a member joined, a report finished. Today goodbase's only outbound channels are notifications (to people) and GoodAudit. Add webhooks as an optional fourth upstream app, `apps/goodbase_webhooks`: an account registers HTTPS endpoints, subscribes them to event types, and the app delivers signed events with retries, a delivery log, and redelivery. It is managed from a settings page, the JSON API, and MCP tools.

The design borrows the outward contract of eventrelay (`eventrelay/eventrelay`, commit `db4b0edc`) and none of its engine. Taken: Standard Webhooks signing, one delivery row per (event, endpoint) with an attempt history, honouring `Retry-After`, and disabling an endpoint that answers 410. Left: a Broadway pipeline per destination polling a table per topic created at runtime, retry timing stored on the shared event row (one failing destination delays the event for all), locks in an array column that nothing releases after a crash, and its Liquid and Lua transformers. Eventrelay also signs a map while sending a separately encoded body, reuses the first destination's delivery row for a second destination on the same topic, and has no SSRF guard, no secret rotation, and no redelivery. This design avoids each of those.

## Goals

- A product declares event types in source modules listed in config, as it declares notification kinds, and sends one with `GoodBase.Webhooks.emit/4` inside the transaction of the change it reports.
- An account manages endpoints: URL, description, subscribed event types (exact names or a whole source), enabled or disabled.
- Each event is delivered to every enabled endpoint that subscribes to its type, signed per Standard Webhooks, retried on its own schedule per endpoint for about 28 hours, and recorded attempt by attempt.
- An endpoint that answers 410, or has failed every delivery for 5 days, is disabled and the account's admins are notified. Re-enabling it resumes its pending deliveries.
- A settings page, a deliveries log with filters, and redelivery of any delivery.
- `/api/v1` operations for everything the settings page does, in the OpenAPI spec, with CLI commands.
- Optional MCP tools to manage endpoints and query deliveries.
- Signing secrets encrypted at rest with Cloak, rotatable with a 24-hour overlap.
- Outbound requests refuse private, loopback, link-local and metadata addresses.
- An example source in dev and test, so a fresh clone can send and watch a delivery end to end.
- The app is optional twice over: it exposes nothing until a product turns it on in config, and a product that never wants it deletes the directory and nothing else breaks.

## Non-goals

- A filter language on endpoints (eventrelay's Predicated). Type matching with a source wildcard covers v1.
- Payload transformers, per-endpoint payload shapes, and batching several events into one request.
- Ordered delivery. Receivers deduplicate and order by `id` and `occurred_at`.
- Inbound webhooks (receiving and verifying other services' webhooks).
- Events emitted by upstream code, such as member changes. Upstream never depends on this app, so only the product calls `emit`. A generic hook in goodbase that webhooks subscribes to can come later.
- Custom headers, mTLS, and per-endpoint timeouts or retry schedules.
- A superadmin view across accounts.

## Anti-goals

- `apps/goodbase` or `apps/goodbase_web` depending on `:goodbase_webhooks` or naming one of its modules.
- A product having to edit `apps/goodbase_webhooks` to add an event type or emit one.
- An event delivered for a transaction that rolled back.
- An event delivered to another account's endpoint.
- A request that reaches an internal address, including through a DNS answer that changed after the URL was checked.
- A signing secret stored in plain text, written to a log, or returned to a read-only API key.
- One slow or failing endpoint delaying deliveries to another.
- A mistyped event type that silently sends nothing.
- Cloak becoming a dependency of a product that deleted the app.

## Constraints

- `apps/goodbase` and `apps/goodbase_web` are upstream and extended through config, behaviours and hooks (root `AGENTS.md`). `apps/goodbase_webhooks` is upstream too: users leave it unmodified, and their event types and `emit` calls live in their own app.
- `config :goodbase_web, :browser_router`, `:api_router` and `config :goodbase, GoodBase.MCP, server:` each name one module, and the product owns them. The webhooks app cannot take them.
- The permission catalog and notification catalog are validated in `GoodBase.Application.start/2`, before this app starts, so webhooks' feature and notification source must be listed in config, not registered at runtime.
- goodbase starts the only `PgFlow` supervisor, from `config :goodbase, PgFlow` in `runtime.exs` (not in test). `PgFlow.start_worker/2` adds workers at runtime, as `GoodBase.Routines.Supervisor` does. Cron schedules are installed by a migration where pg_cron exists, as `CompileNotificationJobs` does.
- `GoodBase.Release.migrate/0` and the root `mix ecto.migrate` run the migrations of every app whose `:ecto_repos` lists `GoodBase.Repo`.
- HTTP goes through Req (`app/AGENTS.md`).
- Module prefixes `GoodBase.Webhooks` and `GoodBaseWeb.Webhooks`, OTP app `:goodbase_webhooks`.
- Follow `app/AGENTS.md` and `DESIGN.md`.

## Approaches

1. **An optional upstream app with an outbox in Postgres and pgflow jobs (picked).** `emit` writes the event and one delivery row per subscribed endpoint in the caller's transaction, then enqueues a delivery job, the same shape as `Notifications.notify/4`. Each delivery row carries its own `next_attempt_at`, so endpoints never wait on each other. No new process architecture.
2. **Eventrelay's model: a pipeline per endpoint polling an events table.** Isolates endpoints, but adds a long-lived process per endpoint, polling load that grows with endpoints, and its own locking and crash recovery. Rejected for an embedded starter.
3. **Webhooks inside `apps/goodbase`.** Simpler wiring and upstream could emit member events, but every product carries the tables, the pages and Cloak. Rejected at review in favour of an optional app.
4. **A hosted service (Svix, Hookdeck).** Least code, but a paid dependency and data leaving the installation. A product can still choose one; goodbase should not.

## Design

### Placement and dependencies

`apps/goodbase_webhooks/mix.exs` depends on `{:goodbase, in_umbrella: true}`, `{:goodbase_web, in_umbrella: true}` and `{:cloak_ecto, "~> 1.3"}`. Unlike routines it depends on goodbase_web at runtime, because its LiveViews, API controllers and route macros live in the same app, so deleting one directory removes everything.

| Module | Role |
|---|---|
| `GoodBase.Webhooks` | The context: endpoints, `emit/4`, deliveries, redelivery, test sends |
| `GoodBase.Webhooks.{Endpoint, Event, Delivery, Attempt}` | Schemas |
| `GoodBase.Webhooks.{Catalog, Source, EventType}` | Event type catalog |
| `GoodBase.Webhooks.{DeliverJob, SweepJob, RetentionJob}` | pgflow jobs |
| `GoodBase.Webhooks.{Sender, Signature, UrlGuard, Schedule}` | One HTTP attempt, signing, the address check, the retry schedule |
| `GoodBase.Webhooks.Vault` | Cloak vault |
| `GoodBase.Webhooks.{Permissions, NotificationSource}` | Feature and notification source to list in config |
| `GoodBase.Webhooks.MCP.{EndpointTools, DeliveryTools, Server}` | MCP components and a standalone server |
| `GoodBase.Webhooks.Example` | The example source, dev and test only |
| `GoodBaseWeb.Webhooks.{EndpointsLive, EndpointLive}` | Settings pages |
| `GoodBaseWeb.Webhooks.Api.*`, `GoodBaseWeb.Webhooks.Schemas.*` | API controllers and OpenAPI schemas |
| `GoodBaseWeb.Webhooks.Routes` | `webhook_routes/0` and `webhook_api_routes/0` macros |

`GoodBase.Webhooks.Application` starts `GoodBase.Webhooks.Supervisor`: the vault, then, only when `config :goodbase, PgFlow` is set, a task that calls `PgFlow.start_worker/2` for the three jobs, as routines does. Before the supervisor it calls `GoodBase.Webhooks.Catalog.validate!/0` and `GoodBase.DebugLog.register(capture: [...])` for its telemetry.

### Turning it on

`config :goodbase_webhooks, ecto_repos: [GoodBase.Repo]` is always set, as routines' is, so the tables exist whether or not the app is on. Upstream config ships the rest commented out next to the routines lines, so a fresh clone serves no webhooks:

```elixir
# config/config.exs
config :goodbase, GoodBase.Authorization, features: [GoodBase.Webhooks.Permissions]
config :goodbase, GoodBase.Notifications, sources: [GoodBase.Webhooks.NotificationSource]
config :goodbase_webhooks, GoodBase.Webhooks, sources: [MyApp.Webhooks.Orders]
config :goodbase_web, :dashboard_nav,
  account: [items: [webhooks: [label: "Webhooks", icon: "hero-bolt",
    path: "/dashboard/accounts/:account_slug/webhooks", permission: "webhooks:view"]]]
```

and in the product's routers:

```elixir
# MyAppWeb.Router (use GoodBaseWeb.BrowserRouter)
import GoodBaseWeb.Webhooks.Routes

account_scope MyAppWeb do
  webhook_routes()
  # the product's own routes
end

# MyAppWeb.ApiRouter (use GoodBaseWeb.ApiRouter), at the top level
import GoodBaseWeb.Webhooks.Routes
webhook_api_routes()
```

`webhook_routes/0` expands to a `scope "/", alias: false` holding the `live` routes, so they name `GoodBaseWeb.Webhooks.*` whatever alias the product's `account_scope` has, and join its `live_session`. `webhook_api_routes/0` expands to `scope "/api/v1", GoodBaseWeb.Webhooks.Api` piped through `:api_authenticated`. Because `GoodBaseWeb.ApiSpec` reads the product's API router, the operations appear in `/api/v1/openapi` once mounted. The README gives a complete three-line router for a product that has none yet.

A half-done setup is loud: mounted API routes whose permissions are not in the catalog stop `:goodbase_web` at start (`ApiAccess.validate_routes/1`), as MCP tools without the feature stop the MCP supervisor (`GoodBase.MCP.Policy`).

`Permission.default_roles` gives new accounts the permissions. Existing accounts get them only through `Authorization.grant_to_template_roles/2` in a data migration of the product's own, which the README shows.

### Removing it

Delete `apps/goodbase_webhooks`, remove the config and router lines that name it, delete `clients/cli/src/commands/webhooks.rs` and its line in `commands.rs`, and run `mix deps.unlock --unused` to drop Cloak. goodbase and goodbase_web compile unchanged. The tables stay in an existing database, which is harmless.

### Event types

```elixir
defmodule MyApp.Webhooks.Orders do
  @behaviour GoodBase.Webhooks.Source
  alias GoodBase.Webhooks.EventType

  def key, do: "orders"
  def name, do: "Orders"

  def types do
    [
      %EventType{name: "orders:paid", label: "Order paid",
        description: "An order's payment succeeded.",
        sample: %{"order_id" => "ord_123", "total_cents" => 4200}}
    ]
  end
end
```

`GoodBase.Webhooks.Catalog` mirrors `GoodBase.Notifications.Catalog`: the configured sources, read on every call; names match `~r/\A[a-z][a-z0-9_]{0,62}:[a-z][a-z0-9_]{0,62}\z/` and start with the source key; no duplicates; `sample` is a string-keyed map that encodes to JSON. `validate!/0` raises at start on any violation. Types are additive: stored endpoints and events name them, so a type is never renamed. An endpoint subscription to a type that left the catalog matches nothing and is shown as unknown on the page.

### Emitting

```elixir
@spec emit(Ecto.UUID.t(), String.t(), map(), keyword()) ::
        {:ok, Event.t() | nil} | {:error, :payload_too_large}
GoodBase.Webhooks.emit(account_id, "orders:paid", %{"order_id" => order.id})
```

Call it inside the transaction of the change it reports. It raises `ArgumentError` for a type outside the catalog. `data` must be a string-keyed map; its encoded envelope is limited to 256 KB. Options: `occurred_at` (default now).

It selects the account's enabled endpoints whose `event_types` contain the type or `"<source>:*"`. With none it inserts nothing and returns `{:ok, nil}`. Otherwise it inserts the event, one pending delivery per endpoint with `next_attempt_at` now, and enqueues `DeliverJob` with `%{"ids" => delivery_ids}` through `PgFlow.enqueue/2`, which writes to the same database in the same transaction. A rollback undoes all of it.

The body sent, fixed at emit time and stored as text on the event so every attempt sends the same bytes:

```json
{"id": "<event uuid>", "type": "orders:paid", "occurred_at": "2026-12-10T15:04:05.123Z", "account": "<account slug>", "data": {...}}
```

### Tables

All in `apps/goodbase_webhooks/priv/repo/migrations`, UUID primary keys, `utc_datetime_usec` timestamps.

| Table | Columns |
|---|---|
| `webhook_endpoints` | `account_id` (FK, cascade), `url`, `description`, `event_types` (`text[]`, not empty), `secret` (binary, Cloak), `previous_secret` (binary, Cloak, null), `previous_secret_expires_at`, `enabled`, `disabled_reason` (`gone`, `failing`, `manual`, null), `disabled_at`, `failing_since`, timestamps |
| `webhook_events` | `account_id` (FK, cascade), `type`, `body` (text, the exact bytes), `test` (bool), `occurred_at`, `inserted_at` |
| `webhook_deliveries` | `event_id` (FK, cascade), `endpoint_id` (FK, cascade), `account_id`, `status` (`pending`, `succeeded`, `failed`), `attempt_count`, `next_attempt_at`, `lease_until`, `delivered_at`, `last_status_code`, timestamps; unique (`event_id`, `endpoint_id`) |
| `webhook_attempts` | `delivery_id` (FK, cascade), `attempted_at`, `manual` (bool), `status_code`, `duration_ms`, `error`, `response_body` (first 4 KB, text) |

Indexes: deliveries on (`endpoint_id`, `inserted_at desc`), on (`account_id`, `inserted_at desc`), and a partial index on `next_attempt_at` where `status = 'pending'`; events on `inserted_at` for retention. An account has at most 20 endpoints (`config :goodbase_webhooks, GoodBase.Webhooks, max_endpoints:`).

Deleting an endpoint deletes its deliveries and attempts. Its events stay until retention.

### Delivery

`DeliverJob` (`queue: :webhook_deliver, max_attempts: 3, base_delay: 10, timeout: 120`) runs `run(%{"ids" => ids})`, or `%{"ids" => [id], "manual" => true}` for a redelivery. Its pgflow retries cover crashes only; delivery outcomes never raise. For each id, sequentially:

1. Lease: `UPDATE ... SET lease_until = now() + 60s WHERE id = $1 AND (lease_until IS NULL OR lease_until < now())`, plus `status = 'pending' AND next_attempt_at <= now()` unless manual. Zero rows means another run has it, or it is not due: skip.
2. Load the endpoint. Disabled: release the lease and leave the delivery pending.
3. Sign and send (`Sender`), record an `Attempt`, update the delivery and endpoint in one transaction, clear the lease.

`Sender` builds the headers:

| Header | Value |
|---|---|
| `content-type` | `application/json` |
| `user-agent` | `"#{GoodBaseWeb.Brand.name()}-Webhooks/1.0"` |
| `webhook-id` | the event id |
| `webhook-timestamp` | Unix seconds at this attempt |
| `webhook-signature` | `v1,<base64 HMAC-SHA256(key, "#{id}.#{timestamp}.#{body}")>`, and a second `v1,...` for `previous_secret` while it is unexpired, space separated |

`key` is the base64-decoded part of the `whsec_` secret. The signed `body` is the stored text, sent as is.

The request is `Req.post` with `connect_options: [timeout: 5_000]`, `receive_timeout: 15_000`, `redirect: false`, `retry: false`, and `decode_body: false`. It connects to the address `UrlGuard` approved, not to a fresh lookup (below). Outcome:

- **2xx**: `succeeded`, `delivered_at`, endpoint `failing_since` cleared.
- **410**: `failed`, and the endpoint is disabled with reason `gone`.
- **Anything else, a timeout, or a refused address**: `attempt_count + 1`. Below 8, the delivery stays pending with `next_attempt_at` from the schedule and `PgFlow.enqueue_at(DeliverJob, %{"ids" => [id]}, next_attempt_at)`; at 8 it is `failed`. Either way the endpoint's `failing_since` is set if empty.

`Schedule` gives the delay before attempts 2 to 8: 5 s, 5 min, 30 min, 2 h, 5 h, 10 h, 10 h (about 28 hours). A `Retry-After` header in seconds or an HTTP date replaces the step when it is longer, capped at 10 h. Each delay gets ±10% jitter.

A manual attempt follows the same outcomes, except that a failure leaves a `failed` delivery failed without scheduling more attempts, and it does not count toward the 8.

After recording a failure, if the endpoint's `failing_since` is more than 5 days old, the endpoint is disabled with reason `failing`. Disabling (for `gone` or `failing`) sends `webhooks:endpoint_disabled` with `Notifications.notify/4` to the account's members, which drops those without `webhooks:manage`. A manual disable records reason `manual` and sends nothing.

Enabling an endpoint clears `disabled_*` and `failing_since`, sets `next_attempt_at = now()` on its pending deliveries, and enqueues them in batches of 500.

`SweepJob` (every minute, under `GoodBase.Notifications.RunLock` with the name `"webhook_sweep"`) enqueues pending deliveries whose `next_attempt_at` is more than 60 seconds past, whose lease is free and whose endpoint is enabled, at most 500 per run. It covers an enqueue lost to a crash between commit and job start, and the gap between a failed `enqueue_at` and its time.

`RetentionJob` (daily) deletes events older than 30 days (`retention_days:` in config), which cascades to their deliveries and attempts.

A migration in the app, like `CompileNotificationJobs`, compiles the three jobs into `pgflow.flows` and installs the two cron schedules where pg_cron exists.

### Outbound URL guard

`UrlGuard.check(url)` returns `{:ok, %{host, port, address}}` or `{:error, reason}`:

- The scheme is `https`. `http` is allowed only for hosts in `config :goodbase_webhooks, GoodBase.Webhooks, allow_hosts: [...]`, which dev and test set to `["localhost", "127.0.0.1"]` and production leaves empty.
- No userinfo in the URL. At most 2,048 characters.
- The host resolves (A and AAAA), and every address is public: not loopback, private (RFC 1918, `fc00::/7`), link-local (`169.254.0.0/16`, `fe80::/10`), CGNAT (`100.64.0.0/10`), unspecified, multicast, broadcast, documentation, or an IPv4-mapped form of any of these. A literal IP is checked the same way. Hosts in `allow_hosts` skip the address check.

It runs when an endpoint is saved (an invalid URL is a changeset error on `url`) and before every attempt. The attempt connects to the checked `address` and sends the original host for `Host` and TLS SNI and certificate verification, so a DNS answer that changes between check and connect cannot reach an internal address. A refused address is recorded as a failed attempt with `error: "address_not_allowed"`.

### Signing secrets

`GoodBase.Webhooks.Vault` (`use Cloak.Vault, otp_app: :goodbase_webhooks`) holds AES-GCM ciphers. Configured `ciphers:` win, and dev and test configs set fixed keys. Otherwise the vault's `init/1` reads `WEBHOOKS_CLOAK_KEY` when it starts, plus `WEBHOOKS_CLOAK_KEY_PREVIOUS` during a key rotation, and tags each cipher with a hash of its key. So a product turns webhooks on in production by setting one variable, with no edit to `runtime.exs`. When `GoodBase.Webhooks.Permissions` is in the catalog and the key is unset, the vault refuses to start, so a release with webhooks on never runs without a key. With webhooks off it starts without ciphers, and every encryption raises, so a secret is never stored in plain text. `GoodBase.Webhooks.Encrypted.Binary` (`use Cloak.Ecto.Binary, vault: GoodBase.Webhooks.Vault`) types `secret` and `previous_secret`.

A secret is `"whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))`. Rotating moves the current secret to `previous_secret` with `previous_secret_expires_at` 24 hours ahead and sets a new one. A second rotation inside the 24 hours replaces the previous secret.

Rotating the Cloak key: move the current key to `WEBHOOKS_CLOAK_KEY_PREVIOUS`, set a new `WEBHOOKS_CLOAK_KEY`, deploy, then run `GoodBase.Webhooks.Release.reencrypt/0` (`mix goodbase_webhooks.reencrypt` in dev), which rewrites every endpoint's secrets with the default cipher, and unset the previous key.

Schemas redact the secret fields (`redact: true`), and `"secret"` is already in the debug log's redact keys.

### Access rules and auditing

`GoodBase.Webhooks.Permissions`, key `"webhooks"`:

| Permission | Description | Default roles |
|---|---|---|
| `webhooks:view` | See this account's webhook endpoints and deliveries | admin |
| `webhooks:manage` | Create, change and delete endpoints, see their secrets, and redeliver | admin |

Members get neither by default, because delivery payloads can carry any data the product emits. (My call.)

Every write in `GoodBase.Webhooks` takes a scope and runs in `Authorization.permission_transaction/3` with `webhooks:manage`. Reads check `webhooks:view` and scope every query to the scope's account. The page, the API and the MCP tools all call these functions.

While impersonating (`Scope.impersonating?/1`), creating an endpoint, changing its URL, revealing a secret and rotating one are refused with `{:error, :unauthorized}`: each hands account data or a credential to an outside party beyond the impersonation.

`GoodBase.Audit.log/4` records, in each write's transaction: `webhook_endpoint.created`, `.updated` (metadata: changed field names), `.deleted`, `.enabled`, `.disabled`, `.secret_revealed`, `.secret_rotated`, and `webhook_delivery.redelivered`. Automatic disables have no scope and are not audited; the notification and `disabled_reason` record them.

### Notification source

`GoodBase.Webhooks.NotificationSource`, key `"webhooks"`, one kind: `webhooks:endpoint_disabled`, permission `webhooks:manage`, defaults `in_app: :immediate, email: :immediate`. Params: `endpoint_id`, `url`, `reason`. `render/2` links to the endpoint page, or returns `path: nil` when the endpoint is gone or the reader lacks `webhooks:view`.

### Settings pages

Under `/dashboard/accounts/:account_slug/webhooks`, gated with `{:require_permission, "webhooks:view"}`, built from the shared components in `DESIGN.md`:

- `EndpointsLive` (`/webhooks`): the endpoints table (URL, subscribed types, status chip, last delivery), an "Add endpoint" button opening an `<.editor_dialog>`, and an empty state that points to the README.
- `EndpointLive` (`/webhooks/:id`): details; edit in an `<.editor_dialog>` with an event type picker grouped by source and a "whole source" option; enable and disable; delete with `<.confirm_dialog>`; "Reveal secret" and "Rotate secret" (secret shown once in a dialog with a copy button); "Send test event" with a type picker; and the deliveries log.
- The deliveries log uses LiveFilter, per `DebugLogLive.Index`: status (select), event type (select), and time (datetime). Selecting a row patches to `/webhooks/:id/deliveries/:delivery_id` and shows the payload and every attempt (time, status code, duration, error, response body as text) with a "Redeliver" button.

Controls that need `webhooks:manage` are hidden without it, and the context refuses forged events regardless.

### Test sends

`Webhooks.send_test(scope, endpoint_id, type)` inserts an event with `test: true` and the type's `sample` as `data`, one delivery to that endpoint only (whether or not it subscribes to the type), and enqueues it. A disabled endpoint is refused with `{:error, :endpoint_disabled}`. Test deliveries carry a "Test" chip in the log. The envelope is unchanged, so a receiver sees exactly what a real event looks like.

### Example source

`GoodBase.Webhooks.Example` declares `example:ping` and `example:order_paid` with samples. `config/dev.exs` and `config/test.exs` list it under `sources:`, as routines lists its example namespace; production config does not. With a receiver on `localhost` (allowed in dev), a fresh clone creates an endpoint, presses "Send test event", and watches the attempt arrive in the log.

### JSON API

Controllers in `GoodBaseWeb.Webhooks.Api`, each with `use OpenApiSpex.ControllerSpecs`, `use GoodBaseWeb.ApiAccess`, `action_fallback GoodBaseWeb.FallbackController` and `tags(["Webhooks"])`. The key's account scopes every call. Lists take `limit` (1 to 100, default 50) and `after`, and return `next_after`, as `/me/notifications` does.

| Operation | Does | Scope | Permission |
|---|---|---|---|
| `GET /api/v1/webhook-event-types` | The types, grouped by source, with samples | read | `webhooks:view` |
| `GET /api/v1/webhook-endpoints` | Endpoints, without secrets | read | `webhooks:view` |
| `POST /api/v1/webhook-endpoints` | Creates one; the 201 body includes `secret` | write | `webhooks:manage` |
| `GET /api/v1/webhook-endpoints/{id}` | One endpoint, without its secret | read | `webhooks:view` |
| `PATCH /api/v1/webhook-endpoints/{id}` | Changes `url`, `description`, `event_types`, `enabled` | write | `webhooks:manage` |
| `DELETE /api/v1/webhook-endpoints/{id}` | Deletes it | write | `webhooks:manage` |
| `GET /api/v1/webhook-endpoints/{id}/secret` | The secret, and the previous one with its expiry while valid | write | `webhooks:manage` |
| `POST /api/v1/webhook-endpoints/{id}/secret/rotate` | New secret, returned once | write | `webhooks:manage` |
| `POST /api/v1/webhook-endpoints/{id}/test` | Queues a test send (`type` in the body); 202 with the delivery | write | `webhooks:manage` |
| `GET /api/v1/webhook-deliveries` | Deliveries, filtered by `endpoint_id`, `status`, `event_type`, `since` | read | `webhooks:view` |
| `GET /api/v1/webhook-deliveries/{id}` | One delivery with its event body and every attempt | read | `webhooks:view` |
| `POST /api/v1/webhook-deliveries/{id}/redeliver` | Queues a manual attempt; 202 with the delivery | write | `webhooks:manage` |

Revealing a secret is a `GET` that needs the write scope, so a read-only key never obtains one. A URL the guard refuses is a 422 with `ValidationErrorResponse` on `url`. Test sends and redelivery to a disabled endpoint are 409. Another account's id is 404. Impersonation does not reach the API, which authenticates by key.

### MCP tools

Two `GoodBase.MCP.Tools` components. A product adds either or both to the `components:` of its own server, or, with no tools of its own, points `config :goodbase, GoodBase.MCP, server:` at `GoodBase.Webhooks.MCP.Server`, which serves both. Listing only `DeliveryTools` lets an agent debug deliveries without changing endpoints.

| Component | Tool | Scope | Permission |
|---|---|---|---|
| `EndpointTools` | `list_webhook_event_types` | read | `webhooks:view` |
| | `list_webhook_endpoints` | read | `webhooks:view` |
| | `get_webhook_endpoint` | read | `webhooks:view` |
| | `create_webhook_endpoint` | write | `webhooks:manage` |
| | `update_webhook_endpoint` | write | `webhooks:manage` |
| | `delete_webhook_endpoint` (`destructiveHint`) | write | `webhooks:manage` |
| | `rotate_webhook_secret` | write | `webhooks:manage` |
| | `send_test_webhook` | write | `webhooks:manage` |
| `DeliveryTools` | `list_webhook_deliveries` | read | `webhooks:view` |
| | `get_webhook_delivery` | read | `webhooks:view` |
| | `redeliver_webhook` | write | `webhooks:manage` |

Read tools carry `readOnlyHint`. Each tool reads `GoodBase.MCP.Context.current().scope` inside `run` and calls the same context functions as the page.

`create_webhook_endpoint` is the only tool that returns a secret: once, in a `secret` field, with a note in both the tool description and the result that MCP will not show it again. `rotate_webhook_secret` returns the endpoint without the new secret and says where a person can reveal it. No tool reveals an existing secret. Tool telemetry and debug log entries never include results.

`get_webhook_delivery` returns each attempt's response body under a field documented as untrusted text from the receiver, so an agent does not follow instructions a hostile endpoint sends back. `send_test_webhook` and `redeliver_webhook` return the delivery id once queued; the agent polls `get_webhook_delivery`, as routines pairs `start_flow` with `get_run`.

### CLI

`clients/cli/src/commands/webhooks.rs` holds a `RESOURCES` table for the twelve operations, chained into `commands::all()` between `base` and `app`, with help files under `help/`. The upstream `openapi.json` snapshot does not include the routes (they are not mounted upstream), so the snapshot test is unaffected; a product that mounts them refreshes the snapshot with `just cli spec`, and the commands already cover it. `just cli check` passes.

### Telemetry

Each attempt emits `[:goodbase_webhooks, :webhooks, :attempt, :stop]` with measurements `duration` and metadata `account_id`, `endpoint_id`, `delivery_id`, `event_type`, `status_code`, `outcome` (`succeeded`, `retrying`, `failed`, `gone`, `refused`) and `manual`. Never the URL's query string, the body or headers. `DeliverJob` sets `Logger.metadata(request_id: event_id)` so an event's attempts share an id. The app registers the event with `GoodBase.DebugLog.register(capture: [...])`.

### Docs

- `app/README.md` gets a "Webhooks" section: turning it on, declaring a source, emitting, the payload and headers, verifying a signature (with a short Elixir example and a link to the Standard Webhooks libraries), retries and disabling, the API and MCP tools, rotating keys, granting the permissions to existing accounts, and removing the app.
- `app/AGENTS.md` gets a short "Webhooks" section with the rules: declare types in a source; `emit` inside the transaction; never insert webhook rows yourself; never log or return a secret outside the paths above.
- Root `AGENTS.md` lists `apps/goodbase_webhooks` as an optional upstream app.

## Testing

Tests in `apps/goodbase_webhooks/test`, each aimed at a mistake this design could plausibly hide:

- `emit` in a transaction that rolls back leaves no event, delivery or job.
- An account with two endpoints subscribed to the same type gets two deliveries, each with its own row; a failure on one leaves the other's `next_attempt_at` untouched (eventrelay's shared-row bugs).
- Type matching: `"orders:*"` matches `orders:paid` and not `order:paid` or `ordersx:paid`; an endpoint in another account never gets a delivery.
- Signature: against a fixed secret, id, timestamp and body, the header equals a vector computed independently (the Standard Webhooks reference test vector), and verification of the bytes actually sent succeeds. During rotation the header carries both signatures, and after expiry only one.
- Against a local Bandit receiver: 2xx succeeds; 500 schedules attempt 2 at about 5 s; `Retry-After: 120` on attempt 2 schedules attempt 3 at 300 s (the step is longer), and `Retry-After: 3600` at 3600 s; 410 disables the endpoint and notifies a member with `webhooks:manage` but not one without; a 302 is a failure, not followed; a receiver that never answers times out at 15 s (use a shorter configured timeout in test) and is recorded.
- The eighth failure marks the delivery failed and schedules nothing.
- A delivery leased by one run is skipped by a concurrent run; an expired lease is taken.
- `UrlGuard` refuses `http://127.0.0.1` outside `allow_hosts`, `https://169.254.169.254`, `https://[::ffff:10.0.0.1]`, `https://10.1.2.3`, a host resolving to a private address (stub the resolver), and `https://user:pass@example.com`; accepts a public address. A host whose resolution changes from public to private between save and send is refused at send.
- A secret is stored encrypted (raw column bytes do not contain it) and round-trips.
- Permissions: a member with `webhooks:view` only cannot create, rotate, reveal or redeliver (context, API 403, MCP `-32003`); an impersonating admin cannot create or reveal.
- API responses match their schemas (`assert_schema/3`); a read-scope key gets 403 on the secret route; another account's endpoint id is 404.
- MCP: `create_webhook_endpoint` returns a secret; `get_webhook_endpoint`, `list_webhook_endpoints` and `rotate_webhook_secret` results contain no secret string.
- Sweep re-enqueues an overdue pending delivery with a free lease and skips one for a disabled endpoint. Re-enabling an endpoint enqueues its pending deliveries.
- Retention deletes a 31-day-old event with its deliveries and attempts and keeps a 29-day-old one.
- Catalog: a duplicate type, a name without its source prefix, or a non-JSON sample raises at `validate!/0`.

Tests that need routes set `:browser_router` and `:api_router` to test routers that call the macros (`async: false`). MCP tests use `GoodBase.MCPEnv.put_mcp_server(GoodBase.Webhooks.MCP.Server)`.

Drive it once with the `verify-goodbase` skill: turn the app on in a scratch config, create an endpoint pointing at a local receiver from the page, send a test event, see the signed request arrive and verify, stop the receiver to see retries in the log, redeliver, and repeat the create, list and redeliver steps through the API and MCP.

Check once by hand, not as a kept test: with `apps/goodbase_webhooks` deleted and its config removed, `mix compile` and `mix test` for goodbase and goodbase_web pass.

## Left to the builder

- Order of work and how it splits into commits.
- How to make Req (Finch and Mint) connect to the checked address while sending the original host for SNI and verification: a custom `connect_options` hostname, or resolving through a Mint transport option. Verify with a test that a host resolving to a private address is never connected to.
- Whether `webhook_routes/0` needs `alias: false` on the scope or on each `live` route, depending on how `Phoenix.LiveView.Router.live/4` expands aliases inside `live_session`.
- Whether `DeliverJob` sends a batch's deliveries one by one or with `Task.async_stream` (bounded, per endpoint) when an emit fans out to many endpoints.
- The exact LiveView layout, within `DESIGN.md`.
- How the tests compile the jobs into `pgflow.flows` without a running PgFlow supervisor (the notification and routines tests show one way).
