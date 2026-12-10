# Inbound webhooks design

## Intent

Products built on goodbase regularly need to receive webhooks from external systems: billing updates, email bounce events, repository events, or custom integrations. Today `apps/goodbase_webhooks` handles only outbound delivery. Extend `apps/goodbase_webhooks` with a generic inbound webhook receiver: superadmins create installation-wide receiver endpoints through the admin UI or JSON API, each gets an opaque public URL and an encrypted signing secret, and goodbase takes care of raw-body capture, rate limiting, signature and auth verification, replay protection, idempotent inbox storage, background processing with retries, attempt history, and manual replay. Product code only implements handler modules that receive verified events and run domain logic.

Start with installation-wide endpoints managed by superadmins, while shaping the schema, public URLs, and handler contract so account-scoped inbound endpoints can be added later without table rewrites or breaking URL changes.

## Goals

- Minimal setup for a product: implement one `GoodBase.Webhooks.Inbound.Handler` module per integration, list it in config, configure the receiver plug, and mount the admin and API route macros.
- Everything integration-specific stays in the handler module: its identity, default verifier, optional custom verification hook, optional metadata extraction, optional synchronous challenge handling, and `handle_event/1`.
- Built-in verifiers for common auth schemes without third-party vendor presets: Standard Webhooks (`:standard_webhooks`), generic HMAC-SHA256 (`:hmac_sha256`), Bearer token (`:bearer`), and custom header secret (`:header_secret`), plus `:custom` delegating to the handler's `verify/3` callback.
- Opaque, unguessable public receiver URLs (`/webhooks/in/whin_<random>`) that work identically for installation-wide endpoints now and account-scoped endpoints later.
- Secrets encrypted at rest with the existing `GoodBase.Webhooks.Vault` (Cloak), supporting both generating a fresh secret and pasting a provider-issued secret on create and rotate, with a 24-hour rotation overlap.
- Durable inbox in Postgres (`inbound_webhook_events`) with atomic `(endpoint_id, external_id)` deduplication, async `PgFlow` processing (`ProcessJob`) with retries and backoff, per-attempt history, and manual replay.
- Rejected requests (unknown token, disabled endpoint, oversized body, bad signature or timestamp, rate-limited) are never stored in Postgres; they emit telemetry captured by `GoodBase.DebugLog` and return clean HTTP status codes.
- Admin UI under `/admin/inbound-webhooks` (endpoint CRUD, copyable receiver URL, secret reveal/rotate, `LiveFilter` event log, payload and attempt inspection, replay) and superadmin `/api/v1/admin/inbound-webhooks/...` endpoints in the OpenAPI spec with CLI commands.
- A reusable `superadmin: true` access rule on `GoodBase.Authorization.Rule` and `GoodBaseWeb.ApiAccess` so installation-wide admin APIs use the same authorization and OpenAPI pipeline as account APIs.
- An example handler in dev and test so a fresh clone can create an endpoint, POST a signed webhook to localhost, and watch it process end to end.
- The optional-app boundary stays intact: `apps/goodbase` and `apps/goodbase_web` never depend on or name `:goodbase_webhooks`, and deleting `apps/goodbase_webhooks` leaves both compiling and passing.

## Non-goals

- Account-scoped inbound endpoints UI, API routes, and account permissions in v1. The schema (`account_id` nullable FK) and opaque URLs are ready for them; account-scoped management comes in a follow-up.
- Named third-party provider presets (Stripe, GitHub, Slack, Linear, etc.). Generic built-in verifiers and the handler's `verify/3`, `extract_metadata/2`, and `handle_challenge/3` hooks cover them without coupling upstream to vendor formats.
- Fan-out from one inbound endpoint to multiple handler modules. One endpoint binds to one handler module; a handler can dispatch internally if needed.
- MCP tools for installation-wide inbound endpoints (MCP is account-scoped; inbound MCP tools can follow with account-scoped endpoints).
- Payload transformation DSLs or declarative schema validation on endpoints. Handlers are Elixir modules and validate payloads directly.
- Mutual TLS (mTLS) or per-endpoint IP allowlists.

## Anti-goals

- `apps/goodbase` or `apps/goodbase_web` depending on `:goodbase_webhooks` or naming one of its modules.
- A product having to edit `apps/goodbase_webhooks` to add an inbound integration or custom signature verifier.
- Verifying signatures against re-encoded JSON rather than the exact raw bytes received on the wire.
- Buffering unbounded request bodies before rejecting an oversized payload.
- Writing rejected or unauthenticated requests to Postgres (so floods cannot fill disk or amplify database writes).
- Storing secrets in plain text, logging them, storing `authorization` or secret headers on event rows, or allowing secret create/reveal/rotate while impersonating.
- Running `handle_event/1` twice for a duplicate delivery sharing `(endpoint_id, external_id)`.
- Blocking the HTTP response while running handler business logic (other than an explicit `handle_challenge/3` handshake).
- A release with inbound webhooks enabled starting without `WEBHOOKS_CLOAK_KEY`.

## Constraints

- `apps/goodbase`, `apps/goodbase_web`, and `apps/goodbase_webhooks` are upstream and unmodified by user apps (root `AGENTS.md`). Handler modules live in the user app and are configured in `config/user_app.exs`.
- `GoodBaseWeb.Endpoint` runs `Plug.Parsers` globally with `body_reader: {GoodBaseWeb.Plugs.CacheBody, :read_body, []}`. Raw-body capture must happen there before JSON decoding.
- `GoodBaseWeb.Router` owns public routes; the user app owns `:browser_router` and `:api_router`. Public inbound webhook ingestion must not require browser sessions, CSRF tokens, CORS, or API keys.
- `GoodBaseWeb.ApiAccess.validate_routes!/0` runs at startup for `:goodbase_web` and requires every keyed `/api/v1` route to declare an `access` rule.
- `goodbase` owns the only `PgFlow` supervisor; `goodbase_webhooks` starts its workers at runtime via `PgFlow.start_worker/1` and compiles jobs via migrations.
- Rate limiting uses `GoodBase.RateLimit` (Hammer ETS + PubSub), which supports inline bucket defaults that config can override or disable.
- Follow `app/AGENTS.md` and `DESIGN.md`.

## Approaches

1. **Extend `apps/goodbase_webhooks` with a durable Postgres inbox and `PgFlow` worker (picked).** Reuses `GoodBase.Webhooks.Vault`, `GoodBase.Webhooks.Signature`, the `PgFlow` worker bootstrap, `Sweep`, `Retention`, and `Release.reencrypt/0`. Two tiny generic hooks in `goodbase_web` (raw-body capture prefix + optional receiver plug forward) keep the dependency boundary clean.
2. **A separate optional app (`apps/goodbase_inbound_webhooks`).** Lets a product delete outbound webhooks while keeping inbound, but duplicates the Cloak vault, env-var key rotation, Standard Webhooks signing code, sweep/retention jobs, and adds a fifth umbrella app. Rejected; outbound tables and routes already stay inactive until configured.
3. **Synchronous HTTP processing without an inbox table.** Simpler initially, but slow or failing handlers cause upstream timeouts and duplicate retries, lose payloads on crashes, and offer no event log or replay. Rejected.

## Design

### Upstream hooks in `goodbase` and `goodbase_web`

Three small, generic additions keep `goodbase` and `goodbase_web` unaware of `goodbase_webhooks`:

1. **Superadmin API access (`GoodBase.Authorization.Rule` and `GoodBaseWeb.ApiAccess`).**
   Add an optional `superadmin: true` flag to `access/2` and `Rule`:

   ```elixir
   access :index, scope: :read, superadmin: true
   access :create, scope: :write, superadmin: true
   ```

   When `superadmin: true`:
   - `permission:` must be omitted or `nil` (raises `ArgumentError` at compile time if a non-nil account permission is also set).
   - `Rule.permitted?(rule, scope)` requires `scope.user.superadmin == true`.
   - `GoodBaseWeb.ApiAccess` still requires a valid API key with the declared `:read` (`api:read`) or `:write` (`api:write`) scope, returning `403` when the user is not a superadmin.
   - `GoodBaseWeb.ApiSpec` records `"superadmin" => true` in the operation's `x-access` extension.

2. **Public receiver plug forward (`GoodBaseWeb.WebhookReceiver` and `GoodBaseWeb.Router`).**
   Add `GoodBaseWeb.WebhookReceiver`, a minimal Plug (shaped like `GoodBaseWeb.BrowserRouter`) that reads `Application.get_env(:goodbase_web, :webhook_receiver_plug)` on each request and returns `404` JSON when `nil`. In `GoodBaseWeb.Router`, mount:

   ```elixir
   scope "/webhooks/in" do
     post "/*path", GoodBaseWeb.WebhookReceiver, []
   end
   ```

   No `:browser`, `:api`, session, CSRF, or CORS pipeline runs on this route. Because it is not under `/api/v1`, `GoodBaseWeb.ApiSpec` and `ApiAccess.keyed_routes/0` ignore it.

3. **Raw-body capture (`GoodBaseWeb.Plugs.CacheBody`).**
   Extend `CacheBody.read_body/2` to match `POST /webhooks/in/*` when `GoodBaseWeb.WebhookReceiver.plug()` is non-nil:
   - Reads up to `limit + 1` bytes where `limit` defaults to `262_144` (256 KB), configurable via `config :goodbase_web, GoodBaseWeb.WebhookReceiver, max_body_bytes: ...`.
   - On `{:ok, body, conn}` where `byte_size(body) <= limit`: stores `conn.assigns.raw_body = body` and returns `{:ok, body, conn}` so `Plug.Parsers` still parses JSON or form bodies normally.
   - On `{:more, body, conn}` or `byte_size(body) > limit`: sets `conn.assigns.raw_body_too_large = true` without keeping the oversized body, and returns `{:ok, "", conn}` (or `"{}"` for JSON content types) so `Plug.Parsers` does not raise before the receiver plug returns `413` and emits rejection telemetry.

### Placement and modules in `apps/goodbase_webhooks`

| Module | Role |
|---|---|
| `GoodBase.Webhooks.Inbound` | Context: endpoint CRUD, secret reveal/rotate, event queries, replay, ingestion persistence |
| `GoodBase.Webhooks.Inbound.{Endpoint, Event, Attempt}` | Ecto schemas |
| `GoodBase.Webhooks.Inbound.{Handler, Catalog}` | Handler behaviour, `use` macro with defaults, startup validation |
| `GoodBase.Webhooks.Inbound.Verifier` | Verifier dispatch and shared secret-matching helpers |
| `GoodBase.Webhooks.Inbound.Verifiers.{StandardWebhooks, HmacSha256, Bearer, HeaderSecret}` | Built-in verifier implementations |
| `GoodBase.Webhooks.Inbound.ProcessJob` | `PgFlow.Job` (`webhook_inbound_process`) leasing and running handlers |
| `GoodBase.Webhooks.Inbound.Example` | Dev and test example handler |
| `GoodBaseWeb.Webhooks.Inbound.Plug` | Public HTTP receiver plug (rate limit, lookup, verify, challenge, enqueue) |
| `GoodBaseWeb.Webhooks.Inbound.{EndpointsLive, EndpointLive}` | Superadmin pages under `/admin/inbound-webhooks` |
| `GoodBaseWeb.Webhooks.Inbound.Api.*`, `GoodBaseWeb.Webhooks.Inbound.Schemas.*` | Superadmin `/api/v1/admin/inbound-webhooks` controllers and OpenAPI schemas |

Updates to existing `apps/goodbase_webhooks` modules:

- `GoodBase.Webhooks.Application`: calls `GoodBase.Webhooks.Inbound.Catalog.validate!/0` alongside `Catalog.validate!/0`, and registers inbound telemetry events with `GoodBase.DebugLog.register/1`.
- `GoodBase.Webhooks.Supervisor`: adds `GoodBase.Webhooks.Inbound.ProcessJob` to `@jobs`.
- `GoodBase.Webhooks.Vault`: requires `WEBHOOKS_CLOAK_KEY` when **either** `GoodBase.Webhooks.Permissions` is in the permission catalog **or** `GoodBase.Webhooks.Inbound.Catalog.handlers() != []`, so an inbound-only deployment never boots without an encryption key.
- `GoodBase.Webhooks.Release`: `reencrypt_all/0` re-encrypts both `GoodBase.Webhooks.Endpoint` and `GoodBase.Webhooks.Inbound.Endpoint` secrets.
- `GoodBase.Webhooks.Sweep` and `GoodBase.Webhooks.Retention`: extended to sweep overdue pending `inbound_webhook_events` and prune inbound events older than `retention_days` (or `inbound_retention_days:` when set).
- `GoodBaseWeb.Webhooks.Routes`: adds `inbound_webhook_admin_routes/0` (for `admin_scope`) and `inbound_webhook_api_routes/0` (for `ApiRouter`).

### Turning it on

Inbound webhooks work independently of outbound webhooks (a product can enable inbound alone, outbound alone, or both):

```elixir
# config/user_app.exs
config :goodbase_webhooks, GoodBase.Webhooks.Inbound,
  handlers: [MyApp.Webhooks.Resend]

config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug

config :goodbase_web, :admin_nav,
  inbound_webhooks: [label: "Inbound webhooks", path: "/admin/inbound-webhooks"]
```

and in the product's routers:

```elixir
# MyAppWeb.Router (use GoodBaseWeb.BrowserRouter)
import GoodBaseWeb.Webhooks.Routes

admin_scope MyAppWeb.Admin do
  inbound_webhook_admin_routes()
end

# MyAppWeb.ApiRouter (use GoodBaseWeb.ApiRouter)
import GoodBaseWeb.Webhooks.Routes
inbound_webhook_api_routes()
```

Set `WEBHOOKS_CLOAK_KEY` in production, as outbound webhooks already require. Removing `apps/goodbase_webhooks` remains deleting the directory, removing those config and router lines, and dropping `clients/cli/src/commands/webhooks.rs`.

### Handler contract

A user app writes one module per integration with `use GoodBase.Webhooks.Inbound.Handler`:

```elixir
defmodule MyApp.Webhooks.Resend do
  use GoodBase.Webhooks.Inbound.Handler,
    key: "resend",
    name: "Resend",
    description: "Receives email delivery and bounce events."

  @impl true
  def handle_event(%GoodBase.Webhooks.Inbound.Event{event_type: "email.bounced", payload: payload}) do
    MyApp.Mail.mark_bounced(payload["data"]["to"])
    :ok
  end

  def handle_event(_event), do: :ignore
end
```

`use GoodBase.Webhooks.Inbound.Handler` accepts:

- `key:` (required) — lowercase identifier matching `~r/\A[a-z][a-z0-9_]{0,62}\z/`. Stored on endpoints and events and never renamed.
- `name:` (required) — human-readable label shown in the admin UI picker.
- `description:` (optional, default `""`) — help text shown when picking the handler.
- `verifier:` (optional, default `:standard_webhooks`) — pins the verification strategy for endpoints using this handler:
  - `:standard_webhooks`
  - `{:hmac_sha256, header: "x-signature", prefix: "sha256=", encoding: :hex}`
  - `:bearer`
  - `{:header_secret, header: "x-webhook-secret"}`
  - `:custom` (handler must implement `verify/3`)
  - `:configurable` (the admin chooses any built-in verifier and its config per endpoint in the UI or API)

Callbacks on `GoodBase.Webhooks.Inbound.Handler`:

- `handle_event(event)` (required) — runs inside `ProcessJob`. Receives `%GoodBase.Webhooks.Inbound.Event{}` (with `id`, `endpoint_id`, `account_id`, `handler`, `external_id`, `event_type`, `payload` decoded from JSON when applicable, `raw_body`, `headers`, `received_at`). Returns:
  - `:ok` — mark `processed`
  - `:ignore` — mark `ignored` (never retried)
  - `{:error, :permanent, reason}` — mark `failed` immediately, no retries
  - `{:error, reason}` — retry according to the backoff schedule (raising or throwing is caught and treated the same)
- `verify(conn, raw_body, secrets)` (optional; required when `verifier: :custom`) — verifies authenticity against the endpoint's active `secrets` list (`[current]` or `[current, previous]` during rotation). Returns `:ok`, `{:ok, %{external_id: ..., event_type: ...}}`, or `{:error, reason}`.
- `extract_metadata(conn, payload)` (optional) — overrides or supplements `%{external_id: binary() | nil, event_type: binary() | nil}` after verification and body parsing. Useful when a standard verifier checks the signature, while the sender puts its event ID or type in a custom header or nested JSON field.
- `handle_challenge(conn, raw_body, payload)` (optional) — runs synchronously after verification and before inbox insertion for handshake probes (such as URL verification). Returns `:continue` (default) or `{:respond, status, headers, body}` to reply immediately without inserting an event.

`GoodBase.Webhooks.Inbound.Catalog.validate!/0` runs at application start and raises `ArgumentError` if any configured module is not a handler, has an invalid or duplicate `key`, specifies an invalid `verifier:` option, or sets `verifier: :custom` without exporting `verify/3`. An endpoint whose stored `handler` left the catalog stops accepting new requests (returns `404` and emits `:unknown_handler` rejection telemetry) and displays an unknown-handler notice in the admin UI.

### Built-in verifiers

All built-in verifiers compare secrets in constant time (`Plug.Crypto.secure_compare/2`) and try every active secret (`[secret]` plus `previous_secret` when `previous_secret_expires_at` is in the future), succeeding if any matches.

1. **`:standard_webhooks`** — requires `webhook-id`, `webhook-timestamp`, and `webhook-signature` headers. Rejects timestamps outside `±tolerance_seconds` (default `300`, configurable in `auth_config`). Verifies `v1,<base64 HMAC-SHA256>` against `"#{id}.#{timestamp}.#{raw_body}"` using `GoodBase.Webhooks.Signature.verify/5` (accepting `whsec_`-prefixed base64 secrets). Extracts `external_id` from `webhook-id` and `event_type` from `payload["type"]` when JSON.
2. **`:hmac_sha256`** — configured with `header` (required, lowercase header name), `prefix` (default `""`, e.g. `"sha256="`), `encoding` (`:hex | :base64`, default `:hex`), and optional `timestamp_header` + `timestamp_tolerance_seconds` (default `300`). Computes HMAC-SHA256 of `raw_body` (or `"#{timestamp}.#{raw_body}"` when `timestamp_header` is set) using the raw secret bytes, encodes as lowercase hex (compared case-insensitively) or base64, strips `prefix`, and compares in constant time.
3. **`:bearer`** — parses `authorization: Bearer <token>` and compares `<token>` against active secrets.
4. **`:header_secret`** — reads the configured `header` (required, lowercase header name) and compares its value against active secrets.

When a handler pins a verifier (anything other than `:configurable`), creating an endpoint automatically sets `auth_type` and `auth_config` from the handler and ignores caller-supplied auth overrides. When a handler sets `verifier: :configurable`, the endpoint form and API let the superadmin choose any of the four built-in verifiers and configure its header/prefix/encoding/tolerance fields.

### Ingestion pipeline

`GoodBaseWeb.Webhooks.Inbound.Plug` handles `POST /webhooks/in/:token`:

1. **IP rate limit**: `GoodBase.RateLimit.check(:inbound_webhook_ip, client_ip, scale: 60_000, limit: 300)`. On denial, set `retry-after`, emit rejection telemetry (`reason: :rate_limited_ip`), return `429`.
2. **Body size check**: If `conn.assigns[:raw_body_too_large]`, emit rejection telemetry (`reason: :payload_too_large`), return `413`.
3. **Endpoint lookup**: Fetch `inbound_webhook_endpoints` by `token`. Unknown token or `enabled == false` returns `404` with no database write and emits rejection telemetry (`reason: :unknown_endpoint` or `:endpoint_disabled`). Returning `404` for both avoids confirming whether a disabled token exists and stops senders from retrying a disabled endpoint.
4. **Handler lookup**: Resolve `endpoint.handler` in `Inbound.Catalog`. Missing handler returns `404` and emits rejection telemetry (`reason: :unknown_handler`).
5. **Endpoint rate limit**: `GoodBase.RateLimit.check(:inbound_webhook_endpoint, endpoint.id, scale: 60_000, limit: 120)`. On denial, set `retry-after`, emit rejection telemetry (`reason: :rate_limited_endpoint`), return `429`.
6. **Verify**: Run the endpoint's verifier (or `handler.verify/3` for `:custom`) with `conn`, `raw_body`, and active secrets. On error, emit rejection telemetry (`reason: reason`, e.g. `:invalid_signature`, `:timestamp_expired`, `:missing_headers`) and return `401` with no database write.
7. **Decode payload**: If `content-type` is JSON, decode `raw_body` with `Jason.decode/1` (invalid JSON returns `400` and emits `:invalid_json`). Non-JSON bodies pass `payload = nil` (handlers still receive `raw_body`).
8. **Challenge hook**: Call `handler.handle_challenge(conn, raw_body, payload)`. If `{:respond, status, headers, body}`, send that response, emit `:challenge` telemetry, and halt without inserting an event.
9. **Extract metadata**: Merge verifier metadata (`external_id`, `event_type`) with `handler.extract_metadata(conn, payload)` (handler values take precedence when non-nil).
10. **Sanitize headers**: Store request headers as a JSON map after stripping `authorization`, `cookie`, `proxy-authorization`, `x-api-key`, and any header named in `auth_config["header"]` when `auth_type == :header_secret`.
11. **Persist and enqueue in one transaction**:
    - Insert into `inbound_webhook_events` with `status: :pending`, `next_attempt_at: now`, `received_at: now`. When `external_id` is non-nil, use `on_conflict: :nothing` on `[:endpoint_id, :external_id]`.
    - If a conflict occurred (zero rows inserted): emit `:duplicate` telemetry and return `200 OK` (`{"status": "duplicate"}`) without enqueueing a job.
    - If inserted: update `endpoint.last_received_at = now`, enqueue `ProcessJob` with `%{"ids" => [event.id]}` via `PgFlow.enqueue/2` inside the same transaction, emit `:received` telemetry, and return `200 OK` (`{"id": event.id, "status": "accepted"}`).

`200 OK` is returned instead of `202` because some third-party webhook senders check strictly for `200` even for asynchronous receivers.

### Tables

Added in a new migration under `apps/goodbase_webhooks/priv/repo/migrations`, UUID primary keys, `utc_datetime_usec` timestamps:

| Table | Columns |
|---|---|
| `inbound_webhook_endpoints` | `id`, `account_id` (FK `accounts`, cascade, **null** for installation-wide), `name` (text, not null), `description` (text), `token` (text, not null, unique; `whin_<32 url-safe bytes>`), `handler` (text, not null), `auth_type` (text, not null), `auth_config` (jsonb, not null, default `{}`), `secret` (binary, Cloak, not null), `previous_secret` (binary, Cloak, null), `previous_secret_expires_at`, `enabled` (bool, default `true`), `last_received_at`, timestamps |
| `inbound_webhook_events` | `id`, `endpoint_id` (FK `inbound_webhook_endpoints`, cascade), `account_id` (FK `accounts`, cascade, nullable), `handler` (text, not null), `external_id` (text, nullable), `event_type` (text, nullable), `status` (`pending`, `processed`, `ignored`, `failed`), `raw_body` (text, not null), `headers` (jsonb, not null, default `{}`), `attempt_count` (int, default `0`), `next_attempt_at`, `lease_until`, `processed_at`, `last_error` (text), `received_at`, timestamps |
| `inbound_webhook_attempts` | `id`, `event_id` (FK `inbound_webhook_events`, cascade), `attempted_at`, `manual` (bool, default `false`), `outcome` (`processed`, `ignored`, `failed`), `duration_ms` (int), `error` (text) |

Indexes and constraints:

- Unique index on `inbound_webhook_endpoints(token)`.
- Index on `inbound_webhook_endpoints(account_id)` (ready for account-scoped queries).
- Partial unique index on `inbound_webhook_events(endpoint_id, external_id) WHERE external_id IS NOT NULL` for atomic idempotency.
- Indexes on `inbound_webhook_events(endpoint_id, received_at DESC)`, `inbound_webhook_events(account_id, received_at DESC)`, `inbound_webhook_events(received_at)` (retention), and partial index on `inbound_webhook_events(next_attempt_at) WHERE status = 'pending'` (sweep).
- Index on `inbound_webhook_attempts(event_id, attempted_at)`.
- Check constraints on `auth_type` (`standard_webhooks`, `hmac_sha256`, `bearer`, `header_secret`, `custom`), `status` (`pending`, `processed`, `ignored`, `failed`), and `outcome` (`processed`, `ignored`, `failed`).

Deleting an endpoint cascades to its events and attempts.

### Processing, retries, sweep, and retention

`GoodBase.Webhooks.Inbound.ProcessJob` (`queue: :webhook_inbound_process, max_attempts: 3, base_delay: 10, timeout: 120`) mirrors `DeliverJob`:

1. Lease the event row with a 60-second `lease_until` (requiring `status = 'pending' AND next_attempt_at <= now()` unless `"manual" => true`). Skip if already leased or not due.
2. Set `Logger.metadata(request_id: event.id)`.
3. Resolve the handler module from `Inbound.Catalog`. If missing, record a permanent failure (`"unknown handler"`).
4. Invoke `handler.handle_event(event)` inside `try ... rescue ... catch` and measure duration in milliseconds.
5. In one transaction, insert an `Inbound.Attempt`, clear `lease_until`, and update the event:
   - `:ok` — `status: :processed`, `processed_at: now`, `next_attempt_at: nil`, `last_error: nil`.
   - `:ignore` — `status: :ignored`, `processed_at: now`, `next_attempt_at: nil`, `last_error: nil`.
   - `{:error, :permanent, reason}` — `status: :failed`, `next_attempt_at: nil`, `last_error: format_error(reason)`.
   - `{:error, reason}` or exception — increment `attempt_count` (unless manual). Reuses `GoodBase.Webhooks.Schedule.next_delay(attempt_count + 1, nil)`: if `{:retry, seconds}`, keep `pending`, set `next_attempt_at`, and call `PgFlow.enqueue_at/3`; at max attempts (8), mark `failed`. Manual replays do not increment `attempt_count` or schedule further retries on failure.

A companion migration (`CompileInboundWebhookJobs`) compiles `webhook_inbound_process` into `pgflow.flows` and updates `pgflow:webhook_jobs_prune` to include it.

- `GoodBase.Webhooks.Sweep` also sweeps up to 500 pending `inbound_webhook_events` whose `next_attempt_at` is more than 60 seconds past with a free lease, enqueueing them to `ProcessJob`.
- `GoodBase.Webhooks.Retention` also deletes `inbound_webhook_events` older than `inbound_retention_days` (defaulting to `retention_days`, 30 days), cascading to their attempts.

### Secrets, access rules, and auditing

- **Secret generation and pasting**: On create and rotate, callers may either omit `secret` to generate one automatically (`whsec_<base64(32 bytes)>` for `:standard_webhooks`, or 32 URL-safe random bytes for other verifiers) or pass a provider-issued `secret` (trimmed, validated non-empty, max 512 bytes; for `:standard_webhooks`, must start with `whsec_` and decode as valid base64 so invalid secrets fail fast at save time instead of rejecting every webhook).
- **Rotation**: Moving the current secret to `previous_secret` sets `previous_secret_expires_at` 24 hours ahead (configurable `overlap_hours: 24`, or `0` to invalidate immediately when rotating a leaked secret).
- **Authorization**: Every function in `GoodBase.Webhooks.Inbound` takes `scope` and verifies `scope.user.superadmin == true` for installation-wide endpoints (`account_id: nil`), returning `{:error, :unauthorized}` otherwise.
- **Impersonation**: Creating an endpoint, updating its handler/auth, revealing its secret, or rotating its secret while `Scope.impersonating?/1` is refused with `{:error, :unauthorized}`.
- **Auditing**: `GoodBase.Audit.log/4` records inside each write transaction: `inbound_webhook_endpoint.created`, `.updated` (metadata: changed field names), `.deleted`, `.enabled`, `.disabled`, `.secret_revealed`, `.secret_rotated`, and `inbound_webhook_event.replayed`. Secret values never enter metadata or logs.

### Admin UI

Mounted under `/admin/inbound-webhooks` via `inbound_webhook_admin_routes()` inside `admin_scope` (superadmins only, rendered inside `<Layouts.admin>` using `DESIGN.md` components):

- `EndpointsLive` (`/admin/inbound-webhooks`): Table of installation-wide endpoints (name, handler, public URL with copy button, auth type, status chip, last received time), "Add endpoint" `<.editor_dialog>`, and an empty state explaining how to register a handler. In the create/edit dialog, choosing a handler displays its description, shows its pinned verifier (or reveals the verifier picker when `:configurable`), and offers a toggle between "Generate secret" and "Paste existing secret".
- `EndpointLive` (`/admin/inbound-webhooks/:id`): Copyable receiver URL (`GoodBaseWeb.Endpoint.url() <> "/webhooks/in/" <> endpoint.token`), handler and verifier summary, edit dialog, enable/disable button, delete `<.confirm_dialog>`, "Reveal secret" and "Rotate secret" dialogs (rotate also supports generate vs. paste, with copy button), and the received events log.
- Events log uses `LiveFilter` (`status` select, `event_type` text/select, `received_at` datetime). Clicking a row patches to `/admin/inbound-webhooks/:id/events/:event_id` and shows the raw/formatted payload, sanitized headers, every processing attempt (time, outcome, duration, error), and a **Replay** button.

### JSON API and CLI

Mounted via `inbound_webhook_api_routes()` in the product's `ApiRouter` under `/api/v1/admin/inbound-webhooks`, piped through `:api_authenticated`, with every controller using `GoodBaseWeb.ApiAccess` (`superadmin: true`) and `OpenApiSpex.ControllerSpecs` (`tags(["Inbound Webhooks"])`):

| Operation | Does | Scope | Access |
|---|---|---|---|
| `GET /api/v1/admin/inbound-webhooks/handlers` | Registered handlers, descriptions, and verifier configs | read | superadmin |
| `GET /api/v1/admin/inbound-webhooks/endpoints` | Installation-wide endpoints, without secrets | read | superadmin |
| `POST /api/v1/admin/inbound-webhooks/endpoints` | Creates an endpoint (accepts optional `secret` or generates one); 201 includes `secret` and `url` | write | superadmin |
| `GET /api/v1/admin/inbound-webhooks/endpoints/{id}` | One endpoint with its `url`, without its secret | read | superadmin |
| `PATCH /api/v1/admin/inbound-webhooks/endpoints/{id}` | Updates `name`, `description`, `enabled`, and (for `:configurable`) `auth_type`/`auth_config` | write | superadmin |
| `DELETE /api/v1/admin/inbound-webhooks/endpoints/{id}` | Deletes the endpoint | write | superadmin |
| `GET /api/v1/admin/inbound-webhooks/endpoints/{id}/secret` | Current secret, plus previous secret and expiry while active | write | superadmin |
| `POST /api/v1/admin/inbound-webhooks/endpoints/{id}/secret/rotate` | Rotates secret (optional `secret` and `overlap_hours` in body); returns new secret once | write | superadmin |
| `GET /api/v1/admin/inbound-webhooks/events` | Events, filtered by `endpoint_id`, `status`, `event_type`, `since`, paginated with `limit` and `after` | read | superadmin |
| `GET /api/v1/admin/inbound-webhooks/events/{id}` | One event with `raw_body`, sanitized `headers`, and attempts | read | superadmin |
| `POST /api/v1/admin/inbound-webhooks/events/{id}/replay` | Enqueues a manual processing attempt; 202 with the event | write | superadmin |

`clients/cli/src/commands/webhooks.rs` adds `inbound-webhook-handlers`, `inbound-webhook-endpoints`, and `inbound-webhook-events` resources alongside the outbound resources, with help files under `clients/cli/help/`.

### Example handler

`GoodBase.Webhooks.Inbound.Example` uses `:standard_webhooks`, logs/accepts `"example:ping"` (`:ok`) and returns `:ignore` for other types. Listed in `config/dev.exs` and `config/test.exs` (never production). In dev, an admin can create an endpoint for `Example` and even point an outbound `GoodBase.Webhooks.Example` endpoint at that local `/webhooks/in/whin_...` URL to test both halves end to end.

### Telemetry

Events registered with `GoodBase.DebugLog.register(capture: [...])`:

- `[:goodbase_webhooks, :inbound, :received]` — metadata: `account_id`, `endpoint_id`, `event_id`, `handler`, `event_type`, `external_id`
- `[:goodbase_webhooks, :inbound, :duplicate]` — metadata: `account_id`, `endpoint_id`, `handler`, `external_id`
- `[:goodbase_webhooks, :inbound, :challenge]` — metadata: `account_id`, `endpoint_id`, `handler`, `status`
- `[:goodbase_webhooks, :inbound, :rejected]` — metadata: `endpoint_id` (nil if unknown), `handler` (nil if unknown), `reason` (`:unknown_endpoint | :endpoint_disabled | :unknown_handler | :payload_too_large | :rate_limited_ip | :rate_limited_endpoint | :invalid_signature | :timestamp_expired | :missing_headers | :invalid_json | :custom_rejected`), `status`
- `[:goodbase_webhooks, :inbound, :attempt, :stop]` — measurements: `duration`; metadata: `account_id`, `endpoint_id`, `event_id`, `handler`, `event_type`, `outcome` (`:processed | :ignored | :retrying | :failed`), `manual`

Never include raw bodies, raw headers, client secrets, or tokens in telemetry metadata.

### Path to account-scoped inbound endpoints

Adding account-scoped inbound endpoints later requires no table rewrites or URL migrations:

- `inbound_webhook_endpoints.account_id` and `inbound_webhook_events.account_id` are already present and indexed.
- Public URLs (`/webhooks/in/whin_<random>`) are globally unique by token, so the ingestion plug already resolves `endpoint.account_id` and copies it onto `Inbound.Event` without changing routes.
- Handlers can later add `scope: :installation | :account | :both` (defaulting to `:installation`) so a handler declares whether accounts may instantiate it.
- Account-scoped management adds dashboard LiveViews under `/dashboard/accounts/:account_slug/webhooks/inbound` and `/api/v1/inbound-webhooks/...` gated by `webhooks:view` / `webhooks:manage`, calling the same context module with an account-scoped filter.

### Docs

- `app/README.md` gets an "Inbound webhooks" subsection under "Webhooks": turning it on, writing a handler module (Standard Webhooks, generic HMAC, Bearer/Header, custom `verify/3`, `extract_metadata/2`, `handle_challenge/3`), configuring endpoints in `/admin/inbound-webhooks` and `/api/v1/admin/inbound-webhooks`, secret rotation, replay, and rate limits.
- `app/AGENTS.md` extends the "Webhooks" section with inbound rules: declare handlers in config; keep integration-specific parsing and verification in the handler module; never store rejected payloads or secret headers; use `superadmin: true` in `ApiAccess` for installation-wide API routes.

## Testing

Targeted tests in `apps/goodbase_webhooks/test` (plus `apps/goodbase/test` and `apps/goodbase_web/test` for the three upstream hooks):

- **Upstream hooks**:
  - `ApiAccess` / `Rule`: `superadmin: true` allows a superadmin's API key with the required scope, returns `403` for a non-superadmin key, refuses insufficient scope with `WWW-Authenticate`, raises at compile time when combined with a non-nil `permission:`, and emits `"superadmin" => true` in `ApiSpec`.
  - `WebhookReceiver` & `CacheBody`: returns `404` when `:webhook_receiver_plug` is unset; preserves exact raw bytes (including whitespace/key order) on `POST /webhooks/in/*` when set; flags bodies over `max_body_bytes` without buffering unbounded data or crashing `Plug.Parsers`.
- **Verifiers**:
  - Standard Webhooks: verifies a request signed by `GoodBase.Webhooks.Signature` (including independent reference vector), rejects tampered byte, rejects expired or future timestamp beyond tolerance, accepts `previous_secret` before expiry and rejects it after expiry.
  - Generic `:hmac_sha256`: verifies hex and base64 signatures, with and without prefix, with and without timestamp header; rejects wrong digest or missing header.
  - `:bearer` and `:header_secret`: accept current and unexpired previous secret, reject wrong value or wrong scheme.
  - `:custom`: calls `handler.verify/3` with active secrets list and merges returned metadata.
- **Ingestion pipeline**:
  - Valid request inserts one `inbound_webhook_events` row, enqueues `ProcessJob` in the same transaction, returns `200`, and strips `authorization`, `cookie`, and configured `:header_secret` headers before storage.
  - Duplicate `(endpoint_id, external_id)` returns `200` without inserting a second event or enqueueing a second job.
  - Unknown token, disabled endpoint, bad signature, oversized body, and rate-limited requests return `404` / `401` / `413` / `429`, leave zero rows in `inbound_webhook_events`, and emit `[:goodbase_webhooks, :inbound, :rejected]` telemetry.
  - `handle_challenge/3` returning `{:respond, 200, ..., ...}` replies synchronously without inserting an event row.
- **Processing & replay**:
  - `:ok` marks `processed`; `:ignore` marks `ignored`; `{:error, :permanent, _}` marks `failed` with no retry; `{:error, _}` and raised exceptions schedule retries up to attempt 8 then mark `failed`.
  - Concurrent `ProcessJob` runs respect `lease_until`; expired leases are reclaimed; manual replay runs on failed or processed events without scheduling retries on failure.
  - `Sweep` re-enqueues overdue pending inbound events; `Retention` deletes events older than `retention_days` and keeps newer ones.
- **Secrets, vault, auth, and impersonation**:
  - Pasting a valid secret and generating a secret both encrypt at rest (raw column bytes do not contain the plaintext) and round-trip; pasting an invalid `whsec_` for `:standard_webhooks` returns a changeset error.
  - `Vault` refuses to start when `WEBHOOKS_CLOAK_KEY` is unset and inbound handlers are configured (even when outbound `Permissions` is not in the catalog).
  - `Release.reencrypt_all/0` re-encrypts inbound endpoints alongside outbound endpoints.
  - Non-superadmin users get `{:error, :unauthorized}` in the context, `404` on `/admin/inbound-webhooks`, and `403` on `/api/v1/admin/inbound-webhooks/*`; impersonating superadmins cannot create, update, reveal, or rotate secrets.
- **API & UI**:
  - API responses match OpenAPI schemas (`assert_schema/3`); read-only superadmin key gets `403` on secret reveal/rotate.
  - Admin LiveViews create an endpoint (both generated and pasted secret), rotate secret, filter events with `LiveFilter`, view payload and attempts, and trigger replay.
- **Catalog validation**: duplicate handler key, malformed key, or `:custom` verifier without `verify/3` raises at `validate!/0`.
- **End-to-end verification**: drive once with `verify-goodbase`, creating an `Example` inbound endpoint in `/admin/inbound-webhooks`, sending a signed webhook to its URL (and testing a bad signature and a duplicate delivery), watching it process, and replaying it. Also confirm once by hand that deleting `apps/goodbase_webhooks` leaves `goodbase` and `goodbase_web` compiling and passing.

## Left to the builder

- Exact commit breakdown and whether `GoodBase.Webhooks.Inbound.Example` also supports testing from the UI with a "Send test webhook" button in dev.
- Exact LiveView layout and copy within `DESIGN.md`.
- Whether `GoodBaseWeb.Webhooks.Inbound.Plug` calls `Plug.Conn.read_body` fallback if a test invokes the plug directly without passing through `GoodBaseWeb.Endpoint`'s `CacheBody`.
- How `inbound_webhook_admin_routes/0` handles `alias: false` inside `admin_scope` (matching `webhook_routes/0` in `account_scope`).
