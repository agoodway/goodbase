# Inbound Webhooks Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Extend `apps/goodbase_webhooks` with a generic, installation-wide inbound webhook receiver managed through `/admin/inbound-webhooks` and `/api/v1/admin/inbound-webhooks/...`, backed by encrypted secrets, pluggable built-in and custom verifiers, a durable idempotent Postgres inbox, and async `PgFlow` processing with retries and replay. Product code only writes handler modules (`use GoodBase.Webhooks.Inbound.Handler`).

**Architecture:** Three small generic hooks in `apps/goodbase` and `apps/goodbase_web` (`superadmin: true` on `Rule`/`ApiAccess`, `GoodBaseWeb.WebhookReceiver` forwarding `POST /webhooks/in/*path`, and raw-body capture with a size cap in `GoodBaseWeb.Plugs.CacheBody`) keep upstream unaware of `goodbase_webhooks`. Inside `apps/goodbase_webhooks`, `GoodBaseWeb.Webhooks.Inbound.Plug` rate-limits, looks up the endpoint by opaque token (`whin_<random>`), verifies the raw bytes against active Cloak-encrypted secrets (using built-in verifiers or the handler's `verify/3`), runs optional `handle_challenge/3`, strips sensitive headers, inserts the event with atomic `(endpoint_id, external_id)` deduplication, and enqueues `GoodBase.Webhooks.Inbound.ProcessJob` in the same transaction. Rejected requests never write to Postgres and only emit telemetry captured by `GoodBase.DebugLog`. Schemas keep nullable `account_id` columns so account-scoped inbound endpoints can be added later without table or URL changes.

**Tech Stack:** Elixir, Ecto, PostgreSQL, pgflow, `cloak_ecto ~> 1.3`, Phoenix LiveView, LiveFilter, OpenApiSpex, `GoodBase.RateLimit` (Hammer), ExUnit, Rust (CLI).

**Spec:** `docs/superpowers/specs/2026-12-10-inbound-webhooks-design.md`. Read it first. Where this plan and the spec disagree, the spec wins; stop and report the conflict.

**Reference code in this repo.** Outbound webhooks in `apps/goodbase_webhooks` is the direct model for Cloak encryption (`vault.ex`, `release.ex`), Standard Webhooks verification (`signature.ex`), `PgFlow` jobs (`deliver_job.ex`, `sweep.ex`, `retention.ex`, `20261210110100_compile_webhook_jobs.exs`), LiveViews (`endpoints_live.ex`, `endpoint_live.ex`), API controllers and OpenAPI schemas (`lib/goodbase_web/webhooks/api/` and `schemas/`), route macros (`routes.ex`), and CLI commands (`clients/cli/src/commands/webhooks.rs`). `GoodBaseWeb.Admin.DebugLogLive.Index` and `FeatureFlagsLive.Index` are the models for `<Layouts.admin>` and `LiveFilter`. `GoodBaseWeb.BrowserRouter` is the model for a runtime-configured forwarding plug.

## Global Constraints

- All paths are under `app/` unless they start with `clients/` or `docs/`. Run mix commands from `app/`.
- `apps/goodbase` and `apps/goodbase_web` never name a `GoodBase.Webhooks` or `GoodBaseWeb.Webhooks` module and never read `:goodbase_webhooks` config. Tasks 1 and 2 are the only tasks that touch `apps/goodbase` or `apps/goodbase_web`, and both add generic primitives only.
- Exact names fixed by the spec:
  - Public route prefix: `POST /webhooks/in/*path`, token format `whin_<32 url-safe bytes>`.
  - Tables: `inbound_webhook_endpoints`, `inbound_webhook_events`, `inbound_webhook_attempts`.
  - Auth types: `standard_webhooks`, `hmac_sha256`, `bearer`, `header_secret`, `custom` (and handler option `:configurable`).
  - Event statuses: `pending`, `processed`, `ignored`, `failed`. Attempt outcomes: `processed`, `ignored`, `failed`.
  - `PgFlow` queue: `webhook_inbound_process`.
  - Admin pages: `/admin/inbound-webhooks`, `/admin/inbound-webhooks/:id`, `/admin/inbound-webhooks/:id/events/:event_id`.
  - API paths: `/api/v1/admin/inbound-webhooks/...` as listed in the spec's table.
  - Telemetry events: `[:goodbase_webhooks, :inbound, :received | :duplicate | :challenge | :rejected]` and `[:goodbase_webhooks, :inbound, :attempt, :stop]`.
- Every admin write goes through a `GoodBase.Webhooks.Inbound` function that takes a `Scope`, verifies `scope.user.superadmin == true`, refuses impersonation on sensitive actions, and logs to `GoodBase.Audit.log/4` inside the transaction. LiveViews and controllers never touch `Repo` or schemas directly.
- Secrets never appear in logs, telemetry metadata, audit metadata, `inspect` output, stored event headers, or any response other than endpoint create, secret reveal, and secret rotate.
- Plain Ecto migrations in `apps/goodbase_webhooks/priv/repo/migrations`, with timestamps after the latest migration in any app (`20261210120000` in `goodbase`). Use `mix ecto.gen.migration` from `apps/goodbase_webhooks`.
- Follow `app/AGENTS.md` and `DESIGN.md`. Keep `@moduledoc`, `@doc`, and `@spec` on public functions (`doctor` requires them).
- Do not commit. The owner commits.
- Finish with `mix precommit` and `just cli check` passing.

## Review Focus

- **Raw bytes verified:** signatures are checked against the exact wire bytes before JSON parsing (whitespace and key order intact), and oversized bodies are rejected at `limit + 1` bytes without crashing `Plug.Parsers`. Pinned in Tasks 2, 5, and 6.
- **No DB writes on rejection:** unknown tokens, disabled endpoints, bad signatures, expired timestamps, oversized bodies, invalid JSON, and rate-limited requests leave zero rows in `inbound_webhook_events` and only emit telemetry. Pinned in Task 6.
- **Idempotency:** duplicate `(endpoint_id, external_id)` deliveries return `200 OK` without inserting a second event or enqueueing a second job. Pinned in Task 6.
- **Secret safety and rotation:** pasted and generated secrets encrypt at rest with Cloak, overlap for 24 hours on rotation (or 0 hours when requested), redact on `inspect`, strip secret headers before storing events, refuse impersonation and read-only API keys, and block production boot when `WEBHOOKS_CLOAK_KEY` is unset even for inbound-only setups. Pinned in Tasks 4, 5, 6, 8, and 10.
- **Superadmin isolation:** non-superadmin users get `{:error, :unauthorized}` in context, `404` on `/admin/inbound-webhooks`, and `403` on `/api/v1/admin/inbound-webhooks/*`. Pinned in Tasks 1, 8, 9, and 10.
- **Concurrent workers and retries:** leased events skip concurrent runs, expired leases are reclaimed, `:ignore` and `{:error, :permanent, _}` never retry, transient failures retry up to attempt 8, and manual replays never schedule retries. Pinned in Task 7.
- **Removability:** deleting `apps/goodbase_webhooks` leaves `goodbase` and `goodbase_web` compiling and passing. Checked in Task 12.

---

### Task 1: Superadmin API access in `Rule`, `ApiAccess`, and `ApiSpec`

**Files:**
- Modify: `apps/goodbase/lib/goodbase/authorization/rule.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/api_access.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/api_spec.ex`
- Test: `apps/goodbase/test/goodbase/authorization/rule_test.exs`
- Test: `apps/goodbase_web/test/goodbase_web/controllers/api/api_test.exs` (or new `apps/goodbase_web/test/goodbase_web/controllers/api/superadmin_api_access_test.exs`)

**Interfaces:**
- Produces:
  - `%GoodBase.Authorization.Rule{scope, permission, superadmin}` with `superadmin: false` default.
  - `Rule.validate!/2` accepts `superadmin: true` (requiring `permission:` to be omitted or `nil`; raises `ArgumentError` if `superadmin: true` is paired with a non-nil permission or non-boolean value).
  - `Rule.new(channel, kind, permission, opts \\ [])` and `Rule.permitted?(rule, scope)` checking `scope.user.superadmin == true` when `rule.superadmin` is true (even if `scope.owner?` is true, an account owner who is not a superadmin is refused).
  - `GoodBaseWeb.ApiAccess` supports `access :index, scope: :read, superadmin: true`.
  - `GoodBaseWeb.ApiSpec` emits `%{"scope" => ..., "permission" => nil, "superadmin" => true}` in `x-access` when `rule.superadmin` is true (keeping existing operations' `x-access` unchanged when `superadmin` is false).

- [ ] **Step 1: Write failing tests**

In `apps/goodbase/test/goodbase/authorization/rule_test.exs`:
- `Rule.validate!/2` accepts `[scope: :read, superadmin: true]` (without `permission:`), rejects `[scope: :read, permission: "members:view", superadmin: true]`, and rejects `[scope: :read, superadmin: "yes"]`.
- `Rule.permitted?/2` with `superadmin: true` returns `true` for a superadmin scope and `false` for a regular account owner scope (`owner?: true`, `user.superadmin: false`).
- `Rule.unknown_permission?/1` returns `false` for a `superadmin: true` rule.

In `apps/goodbase_web/test/goodbase_web/controllers/api/superadmin_api_access_test.exs` (`async: false` with a small test controller and test API router):
- Superadmin API key with `api:read` gets `200`; with only `api:write` gets `403` with `WWW-Authenticate: Bearer error="insufficient_scope", scope="api:read"`.
- Non-superadmin account owner's API key with `api:read` and `api:write` gets `403`.
- `ApiAccess.validate_routes/1` returns `:ok` for a `superadmin: true` controller.
- `ApiSpec.spec()` includes `"superadmin" => true` in `x-access` on the superadmin operation and omits `"superadmin"` on normal account operations.

Run: `mix test apps/goodbase/test/goodbase/authorization/rule_test.exs apps/goodbase_web/test/goodbase_web/controllers/api/superadmin_api_access_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Update `Rule` struct, `validate!/2` (preserve backwards compatibility for `GoodBase.MCP.Tools` callers of `Rule.validate!/2` and `Rule.new/3` — return a 3-tuple or keep `validate!/2` returning `{scope, permission}` and add `validate_options!/2` / `new/4`; check all callers of `Rule.validate!` with `rg` first so MCP tools do not break!).
- Update `GoodBaseWeb.ApiAccess` (`access/2`, `__api_access__/0`, `rules/1`) to pass `superadmin:` through to `Rule.new/4`.
- Update `GoodBaseWeb.ApiSpec.with_access/2` to add `"superadmin" => true` when `rule.superadmin` is true.

Run: `mix test apps/goodbase apps/goodbase_web` — Expected: PASS.

---

### Task 2: Public webhook receiver hook and raw-body capture in `goodbase_web`

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/webhook_receiver.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/router.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/plugs/cache_body.ex`
- Test: `apps/goodbase_web/test/goodbase_web/webhook_receiver_test.exs`

**Interfaces:**
- Produces:
  - `GoodBaseWeb.WebhookReceiver` (`@behaviour Plug`):
    - `plug() :: module() | nil` reads `Application.get_env(:goodbase_web, :webhook_receiver_plug)`.
    - `max_body_bytes() :: pos_integer()` reads `config :goodbase_web, GoodBaseWeb.WebhookReceiver, max_body_bytes:` (default `262_144`).
    - When `plug()` is `nil`, answers `404` JSON (`%{"error" => "Not found"}`) and halts; otherwise dispatches `plug.call(conn, plug.init([]))`.
  - `GoodBaseWeb.Router`: `scope "/webhooks/in" do post "/*path", GoodBaseWeb.WebhookReceiver, [] end` (no `:browser`, no `:api`, no session/CSRF/CORS).
  - `GoodBaseWeb.Plugs.CacheBody.read_body/2`: when `method == "POST"`, `path_info` starts with `["webhooks", "in", _ | _]`, and `GoodBaseWeb.WebhookReceiver.plug() != nil`:
    - Reads up to `max_body_bytes + 1` bytes.
    - When within limit: assigns `:raw_body` and returns `{:ok, body, conn}`.
    - When over limit (`:more` or `byte_size(body) > limit`): assigns `raw_body_too_large: true` and returns `{:ok, fallback_body, conn}` (`"{}"` for JSON content types, `""` otherwise) so `Plug.Parsers` does not raise before the receiver plug answers `413`.

- [ ] **Step 1: Write failing tests**

In `apps/goodbase_web/test/goodbase_web/webhook_receiver_test.exs` (`async: false`, restoring `:webhook_receiver_plug` and `max_body_bytes` in `on_exit`):
- With `:webhook_receiver_plug` unset (`nil`), `POST /webhooks/in/whin_abc` returns `404`.
- With a small test plug set as `:webhook_receiver_plug`:
  - `POST /webhooks/in/whin_abc` with JSON containing custom formatting (`~s|{"b":  2, "a": 1}|`) delivers exact `conn.assigns.raw_body == ~s|{"b":  2, "a": 1}|` alongside parsed `conn.body_params`.
  - Non-JSON body (`text/plain`) delivers exact `conn.assigns.raw_body`.
  - Body exceeding `max_body_bytes` (set to 64 bytes in test) reaches the test plug with `conn.assigns.raw_body_too_large == true` without `Plug.Parsers` raising a parse error.
  - `GET /webhooks/in/whin_abc` is not matched (404 / NoRouteError).
  - `GoodBaseWeb.ApiSpec.spec().paths` and `GoodBaseWeb.ApiAccess.keyed_routes()` do not include `/webhooks/in`.

Run: `mix test apps/goodbase_web/test/goodbase_web/webhook_receiver_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Create `GoodBaseWeb.WebhookReceiver`.
- Add the `/webhooks/in` scope to `GoodBaseWeb.Router`. Check Sobelow (`mix sobelow --root apps/goodbase_web --config`) to confirm no CSRF warning was added; do not modify unrelated `.sobelow-skips` entries.
- Extend `GoodBaseWeb.Plugs.CacheBody.read_body/2` with a clause for `POST /webhooks/in/*` guarded by `WebhookReceiver.plug() != nil`. Ensure `read_body` preserves exact bytes and handles JSON vs non-JSON content types cleanly on overflow.

Run: `mix test apps/goodbase_web` — Expected: PASS.

---

### Task 3: Handler behaviour, catalog, and dev/test example handler

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound/handler.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound/catalog.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound/example.ex`
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks/application.ex`
- Modify: `config/dev.exs` and `config/test.exs` (register `GoodBase.Webhooks.Inbound.Example` in `handlers:`)
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/catalog_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Webhooks.Inbound.Handler` behaviour and `__using__/1`:
    - Options: `key:` (required), `name:` (required), `description:` (default `""`), `verifier:` (default `:standard_webhooks`).
    - Callbacks: `key/0`, `name/0`, `description/0`, `verifier/0`, `handle_event/1` (required), and optional `verify/3`, `extract_metadata/2`, `handle_challenge/3`.
    - Default overridable implementations: `extract_metadata(_conn, _payload), do: %{}`, `handle_challenge(_conn, _raw_body, _payload), do: :continue`.
    - Valid `verifier:` specs: `:standard_webhooks`, `{:hmac_sha256, opts}` (keyword list with string `:header`, optional `:prefix`, `:encoding`, `:timestamp_header`, `:timestamp_tolerance_seconds`), `:bearer`, `{:header_secret, header: "..."}`, `:custom`, `:configurable`.
  - `GoodBase.Webhooks.Inbound.Catalog`:
    - `handlers/0`, `fetch/1`, `fetch!/1`, `known?/1`, `validate!/0`.
    - Reads `config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [...]` on every call (matching `GoodBase.Webhooks.Catalog`).
    - `validate!/0` checks each module loads, implements the handler callbacks, has a key matching `~r/\A[a-z][a-z0-9_]{0,62}\z/`, has no duplicate keys, has a valid `verifier/0`, and exports `verify/3` whenever `verifier() == :custom`.
  - `GoodBase.Webhooks.Inbound.Example`: `key: "example"`, `name: "Example"`, `verifier: :standard_webhooks`; returns `:ok` on `event_type == "example:ping"` and `:ignore` on other event types.
  - `GoodBase.Webhooks.Application.start/2`: calls `Inbound.Catalog.validate!()` and registers outbound + inbound telemetry events with `GoodBase.DebugLog.register(capture: [...])`.

- [ ] **Step 1: Write failing tests**

In `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/catalog_test.exs` (`async: false`, restoring config in `on_exit`):
- `Example` is listed in test config (`Catalog.fetch("example") == {:ok, GoodBase.Webhooks.Inbound.Example}`).
- `validate!/0` passes for handlers using `:standard_webhooks`, `{:hmac_sha256, header: "x-sig"}`, `:bearer`, `{:header_secret, header: "x-token"}`, `:configurable`, and `:custom` (with `verify/3` defined).
- `validate!/0` raises `ArgumentError` for:
  - a non-handler module
  - an uppercase or malformed key (`"Stripe"`, `"bad-key"`)
  - duplicate keys across two modules
  - an invalid `verifier:` option (e.g. `:unknown`, `{:hmac_sha256, []}` missing `:header`, `{:header_secret, []}`)
  - `verifier: :custom` on a module that does not export `verify/3`.
- A handler using `use GoodBase.Webhooks.Inbound.Handler` without overriding optional callbacks gets `description() == ""`, `verifier() == :standard_webhooks`, `extract_metadata(conn, %{}) == %{}`, and `handle_challenge(conn, "", %{}) == :continue`.

Run: `mix test apps/goodbase_webhooks/test/goodbase/webhooks/inbound/catalog_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Write `Handler`, `Catalog`, and `Example`.
- Update `GoodBase.Webhooks.Application.start/2` to call `Inbound.Catalog.validate!()` and `GoodBase.DebugLog.register(capture: [...])` for the five inbound telemetry events (plus the existing outbound attempt event if not already registered).
- Add `config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [GoodBase.Webhooks.Inbound.Example]` to `config/dev.exs` and `config/test.exs`.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 4: Tables, schemas, vault check, and key re-encryption

**Files:**
- Create: `apps/goodbase_webhooks/priv/repo/migrations/<ts>_create_inbound_webhooks.exs` (timestamp > `20261210120000`)
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound/{endpoint,event,attempt}.ex`
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks/vault.ex`
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks/release.ex`
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/endpoint_test.exs`
- Modify: `apps/goodbase_webhooks/test/goodbase/webhooks/vault_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Webhooks.Inbound.Endpoint`:
    - Schema `inbound_webhook_endpoints` with all spec columns (`account_id` nullable FK, `name`, `description`, `token`, `handler`, `auth_type` enum, `auth_config` map, `secret` and `previous_secret` as `GoodBase.Webhooks.Encrypted.Binary` with `redact: true`, `previous_secret_expires_at`, `enabled`, `last_received_at`).
    - `new_token/0 :: String.t()` returns `"whin_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)`.
    - `new_secret(auth_type) :: String.t()` returns `"whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))` for `:standard_webhooks` and `Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)` for other auth types.
    - `active_secrets(endpoint, now \\ DateTime.utc_now()) :: [String.t()]` returns `[secret]` or `[secret, previous_secret]` when `previous_secret` is present and `previous_secret_expires_at` is in the future.
    - `validate_secret(auth_type, secret)` validates non-empty, max 512 bytes, and for `:standard_webhooks` requires `"whsec_"` prefix + valid base64 payload.
    - `create_changeset/2` and `update_changeset/2`: validate handler in `Inbound.Catalog`, enforce pinned verifier vs `:configurable` auth_type/auth_config validation (`header` required for `:hmac_sha256` and `:header_secret`, `encoding` in `["hex", "base64"]`, `timestamp_tolerance_seconds` positive integer).
  - `GoodBase.Webhooks.Inbound.Event`:
    - Schema `inbound_webhook_events` with all spec columns plus virtual `:payload` field (decoded JSON when available) for handler convenience.
  - `GoodBase.Webhooks.Inbound.Attempt`:
    - Schema `inbound_webhook_attempts` with all spec columns.
  - `GoodBase.Webhooks.Vault.init/1`: requires `WEBHOOKS_CLOAK_KEY` when either `GoodBase.Webhooks.Permissions in Catalog.features()` or `GoodBase.Webhooks.Inbound.Catalog.handlers() != []`.
  - `GoodBase.Webhooks.Release.reencrypt_all/0`: re-encrypts both outbound `Endpoint` and `Inbound.Endpoint` rows and returns total count.

- [ ] **Step 1: Write failing tests**

In `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/endpoint_test.exs`:
- Encrypted round-trip: raw `secret` column read with `Repo.query!` does not contain the plaintext; `inspect(endpoint)` does not contain the secret.
- `new_token/0` starts with `"whin_"` and unique index rejects duplicate tokens.
- `create_changeset/2`:
  - Rejects unknown handler key.
  - For a handler pinning `:standard_webhooks`, derives `auth_type: :standard_webhooks` and ignores caller-supplied `auth_type: :bearer`.
  - For a `:configurable` handler, validates `auth_type` and `auth_config` (rejects `:hmac_sha256` without `"header"`, rejects `:header_secret` without `"header"`, rejects `:custom` on a `:configurable` handler).
  - For `:standard_webhooks`, rejects a pasted secret without `"whsec_"` or with invalid base64; accepts a valid `"whsec_..."` secret.
- Partial unique index on `inbound_webhook_events(endpoint_id, external_id)`: rejects duplicate non-nil `external_id` for the same endpoint, allows two events with `external_id: nil` on the same endpoint, and allows the same `external_id` on two different endpoints.
- `active_secrets/2` includes `previous_secret` before `previous_secret_expires_at` and excludes it after expiry.
- `Release.reencrypt_all/0` re-encrypts `Inbound.Endpoint` secrets under the default cipher (checking raw tag changes and round-trip decryption).

In `apps/goodbase_webhooks/test/goodbase/webhooks/vault_test.exs`:
- With outbound `Permissions` absent from `Authorization.Catalog` and inbound `handlers: [GoodBase.Webhooks.Inbound.Example]` present, `Vault.init([])` with `WEBHOOKS_CLOAK_KEY` unset raises an error mentioning `WEBHOOKS_CLOAK_KEY`.

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Generate migration with `mix ecto.gen.migration create_inbound_webhooks` from `apps/goodbase_webhooks` and add the three tables, indexes, and check constraints from the spec.
- Implement `Inbound.{Endpoint, Event, Attempt}`.
- Update `Vault.init/1` and `Release.reencrypt_all/0`.

Run: `mix ecto.migrate && mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 5: Built-in verifiers and custom verification dispatch

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound/verifier.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound/verifiers/{standard_webhooks,hmac_sha256,bearer,header_secret}.ex`
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/verifier_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Webhooks.Inbound.Verifier.verify(endpoint, handler, conn, raw_body, opts \\ []) :: {:ok, %{optional(:external_id) => String.t() | nil, optional(:event_type) => String.t() | nil}} | {:error, atom()}`
  - Supports `opts[:now]` (default `DateTime.utc_now()`) for deterministic timestamp-window tests.
  - Built-in verifiers:
    - `StandardWebhooks`: checks `webhook-id`, `webhook-timestamp` (integer unix seconds within `±tolerance_seconds`, default 300), `webhook-signature`; delegates signature verification to `GoodBase.Webhooks.Signature.verify/5` across active secrets; returns `{:ok, %{external_id: id}}` (and event type is read from decoded JSON `payload["type"]` during ingestion if present).
    - `HmacSha256`: reads `header` from `auth_config`, strips optional `prefix`, optionally validates `timestamp_header` within `timestamp_tolerance_seconds` (default 300) and signs `"#{ts}.#{raw_body}"` else `raw_body`, encodes `:hex` (case-insensitive compare after downcasing) or `:base64`, compares with `Plug.Crypto.secure_compare/2` across active secrets.
    - `Bearer`: parses `authorization: Bearer <token>`, compares with `Plug.Crypto.secure_compare/2` across active secrets.
    - `HeaderSecret`: reads `auth_config["header"]`, compares with `Plug.Crypto.secure_compare/2` across active secrets.
  - `:custom`: calls `handler.verify(conn, raw_body, active_secrets)` and normalizes `:ok` to `{:ok, %{}}`, `{:ok, map}` to `{:ok, map}`, `{:error, reason}` to `{:error, reason}`.

- [ ] **Step 1: Write failing tests**

In `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/verifier_test.exs`:
- `:standard_webhooks`:
  - Verifies the Standard Webhooks reference vector (matching `signature_test.exs`) with matching `now`, returning `{:ok, %{external_id: "msg_p5jXN8AQM9LWM0D4loKWxJek"}}`.
  - Verifies a request signed by `GoodBase.Webhooks.Signature.header/4`.
  - Rejects tampered body byte (`:invalid_signature`), missing header (`:missing_headers`), non-integer timestamp (`:invalid_timestamp`), timestamp older than 300s or more than 300s in the future (`:timestamp_expired`), and respects custom `timestamp_tolerance_seconds`.
  - Accepts signature signed with unexpired `previous_secret` and rejects once expired.
- `:hmac_sha256`:
  - Verifies hex digest with `prefix: "sha256="` (both lowercase and uppercase hex from sender) and base64 digest without prefix.
  - Verifies with `timestamp_header` set (signed over `"#{ts}.#{raw_body}"`) and rejects stale timestamp.
  - Rejects missing header, wrong prefix, wrong digest; accepts unexpired `previous_secret`.
- `:bearer`:
  - Accepts `Authorization: Bearer <secret>` and unexpired `previous_secret`; rejects `Basic ...`, missing header, and wrong token.
- `:header_secret`:
  - Accepts matching custom header value and unexpired `previous_secret`; rejects missing or mismatched header.
- `:custom`:
  - Passes `[current, previous]` to `handler.verify/3`, propagates `{:ok, %{external_id: ..., event_type: ...}}`, normalizes `:ok`, and maps `{:error, reason}` to `{:error, reason}`.

Run: `mix test apps/goodbase_webhooks/test/goodbase/webhooks/inbound/verifier_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Write `Verifier` and the four built-in verifier modules. Ensure every secret comparison uses `Plug.Crypto.secure_compare/2` and never leaks secrets in errors.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 6: Public ingestion plug, inbox persistence, and job compile migration

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound.ex` (ingestion `receive_event/2` + `enqueue!/1` for now; Task 8 completes admin CRUD)
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound/process_job.ex` (`use PgFlow.Job`, stub `run/1` returning `%{}`; Task 7 fills it in)
- Create: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/inbound/plug.ex`
- Create: `apps/goodbase_webhooks/priv/repo/migrations/<ts>_compile_inbound_webhook_jobs.exs`
- Create: `apps/goodbase_webhooks/test/support/inbound_webhooks_fixtures.ex`
- Test: `apps/goodbase_webhooks/test/goodbase_web/webhooks/inbound/plug_test.exs`

**Interfaces:**
- Produces:
  - `GoodBaseWeb.Webhooks.Inbound.Plug` (`@behaviour Plug`): implements the 11-step ingestion pipeline from the spec (`POST /webhooks/in/:token`):
    1. IP rate limit (`:inbound_webhook_ip`, default `scale: 60_000, limit: 300`, via `GoodBaseWeb.ClientIP.get/1`).
    2. Oversized body check (`conn.assigns[:raw_body_too_large]`) → `413`.
    3. Endpoint lookup by `token`; unknown or `enabled == false` → `404` (no DB write).
    4. Handler lookup in `Inbound.Catalog`; unknown → `404` (no DB write).
    5. Endpoint rate limit (`:inbound_webhook_endpoint`, default `scale: 60_000, limit: 120`).
    6. `Verifier.verify/4` → on error `401` (no DB write).
    7. Decode JSON when `content-type` is JSON (`application/json` or `+json`); invalid JSON → `400` (no DB write). Non-JSON passes `payload = nil`.
    8. `handler.handle_challenge(conn, raw_body, payload)` → on `{:respond, status, headers, body}`, reply immediately without DB insert and emit `:challenge` telemetry.
    9. Merge verifier metadata (`external_id`, `event_type`, plus `payload["type"]` fallback for `:standard_webhooks`) with `handler.extract_metadata(conn, payload)` (handler non-nil values win).
    10. Sanitize headers: strip `authorization`, `cookie`, `proxy-authorization`, `x-api-key`, and `auth_config["header"]` when `auth_type == :header_secret`.
    11. Single transaction in `Inbound.record_event/2`: insert event (`on_conflict: :nothing` on `[:endpoint_id, :external_id]` when `external_id` is non-nil), update `endpoint.last_received_at`, enqueue `ProcessJob` with `%{"ids" => [event.id]}`. Return `200` `{"id": ..., "status": "accepted"}` or `200` `{"status": "duplicate"}`.
  - `CompileInboundWebhookJobs` migration: creates `webhook_inbound_process` (`max_attempts: 3, base_delay: 10, timeout: 120`) in `pgflow.flows` and updates the `pgflow:webhook_jobs_prune` cron schedule (where `pg_cron` exists) to prune `webhook_inbound_process` alongside the outbound queues.

- [ ] **Step 1: Write failing tests**

In `apps/goodbase_webhooks/test/goodbase_web/webhooks/inbound/plug_test.exs` (`async: false`, setting `:webhook_receiver_plug` to `GoodBaseWeb.Webhooks.Inbound.Plug` and attaching a telemetry handler to assert events):
- Valid Standard Webhooks POST through `GoodBaseWeb.Endpoint` returns `200` with `%{"id" => id, "status" => "accepted"}`, stores one `Inbound.Event` with exact `raw_body`, updates `endpoint.last_received_at`, enqueues one `webhook_inbound_process` run in `pgflow.runs`, and emits `[:goodbase_webhooks, :inbound, :received]`.
- Repeating the exact same request (same `webhook-id`) returns `200` with `%{"status" => "duplicate"}`, inserts no second event, enqueues no second job, and emits `[:goodbase_webhooks, :inbound, :duplicate]`.
- Sensitive header stripping: `:bearer` request does not store `authorization` in `event.headers`; `:header_secret` with `header: "x-my-secret"` does not store `x-my-secret` in `event.headers`; `cookie` is never stored.
- Rejected requests leave zero rows in `inbound_webhook_events` and emit `[:goodbase_webhooks, :inbound, :rejected]` with the expected `:reason` and no secret or raw body in metadata:
  - unknown token → `404`, `reason: :unknown_endpoint`
  - disabled endpoint → `404`, `reason: :endpoint_disabled`
  - bad signature → `401`, `reason: :invalid_signature`
  - expired timestamp → `401`, `reason: :timestamp_expired`
  - oversized body (with low `max_body_bytes` in test) → `413`, `reason: :payload_too_large`
  - malformed JSON with `content-type: application/json` → `400`, `reason: :invalid_json`
  - rate limit exceeded (with `RateLimit` enabled in test + `RateLimit.reset/0`) → `429` with `retry-after`, `reason: :rate_limited_endpoint` / `:rate_limited_ip`.
- Custom `handle_challenge/3` returning `{:respond, 200, [{"content-type", "text/plain"}], "challenge_ok"}` replies `200` with `"challenge_ok"`, stores zero events, and emits `[:goodbase_webhooks, :inbound, :challenge]`.
- Custom `extract_metadata/2` overrides `external_id` and `event_type` stored on the event.
- Non-JSON (`text/plain`) payload with `:hmac_sha256` succeeds and stores `raw_body`.

Run: `mix test apps/goodbase_webhooks/test/goodbase_web/webhooks/inbound/plug_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Write `CompileInboundWebhookJobs` migration and run `mix ecto.migrate`.
- Write stub `ProcessJob`, `Inbound.record_event/2`, `Inbound.enqueue!/1`, and `GoodBaseWeb.Webhooks.Inbound.Plug`.
- Note on `Plug.Parsers` + invalid JSON: when `Plug.Parsers` encounters invalid JSON on `POST /webhooks/in/*`, decide cleanly whether `CacheBody` or a custom parser wrapper prevents `Plug.Parsers.ParseError` so the plug can emit `:invalid_json` telemetry after verification (or verify first, then decode JSON in the plug!). **Tip:** if `CacheBody` returns `{:ok, "", conn}` for `POST /webhooks/in/*` (keeping exact bytes in `conn.assigns.raw_body`) and `Inbound.Plug` decodes JSON itself *after* signature verification, then: (a) unauthenticated invalid JSON never wastes JSON-decoding CPU and is rejected at step 6 with `401` if unsigned, and (b) verified invalid JSON returns clean `400` JSON with `:invalid_json` telemetry! Update `CacheBody` in Task 2 or here if needed and verify Task 2's test aligns.

Run: `mix ecto.migrate && mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 7: Processing job, retries, sweep, and retention

**Files:**
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound/process_job.ex`
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks/supervisor.ex` (add `ProcessJob` to `@jobs`)
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks/sweep.ex` (sweep overdue pending inbound events)
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks/retention.ex` (prune expired inbound events)
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/process_job_test.exs`
- Modify: `apps/goodbase_webhooks/test/goodbase/webhooks/sweep_retention_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Webhooks.Inbound.ProcessJob.run(%{"ids" => ids} | %{"ids" => [id], "manual" => true}) :: map()` returns outcome counts.
  - Populates virtual `event.payload` (decoded JSON map or `nil`) before invoking `handler.handle_event(event)`.
  - Emits `[:goodbase_webhooks, :inbound, :attempt, :stop]` with `%{duration: duration_ms}` and metadata `%{account_id, endpoint_id, event_id, handler, event_type, outcome, manual}`.
  - `Sweep.run/0` sweeps both outbound deliveries and inbound events (up to 500 each, pending, >60s past `next_attempt_at`, free lease).
  - `Retention.run/1` prunes both outbound events and inbound events older than `inbound_retention_days` (defaulting to `retention_days`, 30).

- [ ] **Step 1: Write failing tests**

In `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/process_job_test.exs` (stubbing `PgFlow.enqueue_at/3` with `Mimic`, matching `deliver_job_test.exs`):
- `:ok` marks `status: :processed`, sets `processed_at`, clears `lease_until` and `next_attempt_at`, inserts one `Inbound.Attempt` with `outcome: :processed`, emits telemetry.
- `:ignore` marks `status: :ignored`, sets `processed_at`, inserts one `Inbound.Attempt` with `outcome: :ignored`, does not call `enqueue_at`.
- `{:error, :permanent, "bad payload"}` marks `status: :failed` immediately with `last_error`, does not call `enqueue_at`.
- `{:error, :timeout}` and a raised `RuntimeError` increment `attempt_count`, record `Inbound.Attempt` with `outcome: :failed` and formatted `error`, set `next_attempt_at`, and call `PgFlow.enqueue_at/3`.
- Eighth failure marks `status: :failed` and does not call `enqueue_at`.
- Unknown handler (removed from catalog after receipt) marks `status: :failed` permanently with `"unknown handler"` error.
- Lease: live `lease_until` skips the event; expired `lease_until` runs it.
- Manual replay (`"manual" => true`): runs a `failed` or `processed` event, records `manual: true`, leaves `attempt_count` unchanged, and on failure does not call `enqueue_at` or overwrite `failed` status into `pending`.

In `apps/goodbase_webhooks/test/goodbase/webhooks/sweep_retention_test.exs`:
- Sweep enqueues an overdue pending inbound event (2 minutes past, free lease) and skips one 30 seconds past or with a live lease.
- Retention deletes a 31-day-old inbound event and its attempts, and keeps a 29-day-old one.

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Implement `ProcessJob.run/1` modelled directly on `DeliverJob.run/1`, wrapping `handler.handle_event/1` in `try ... rescue ... catch`, setting `Logger.metadata(request_id: event.id)`, reusing `GoodBase.Webhooks.Schedule.next_delay(event.attempt_count + 1, nil)`.
- Add `GoodBase.Webhooks.Inbound.ProcessJob` to `@jobs` in `GoodBase.Webhooks.Supervisor`.
- Extend `Sweep` and `Retention` to cover `Inbound.Event`.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 8: Superadmin context for inbound endpoints and events

**Files:**
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks/inbound.ex`
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/context_test.exs`

**Interfaces:** every function takes a `Scope` first and requires `scope.user.superadmin == true` (for installation-wide endpoints where `account_id` is nil); otherwise returns `{:error, :unauthorized}`:

- `list_handlers(scope)`
- `list_endpoints(scope)` (returns installation-wide endpoints, newest first)
- `get_endpoint(scope, id)` (returns `{:error, :not_found}` if missing or not installation-wide)
- `create_endpoint(scope, attrs)` (generates `token` and generates or validates pasted `secret`; refuses while impersonating; audits `inbound_webhook_endpoint.created`)
- `update_endpoint(scope, id, attrs)` (updates `name`, `description`, `enabled`, and for `:configurable` handlers `auth_type`/`auth_config`; refuses auth/handler changes while impersonating; audits `inbound_webhook_endpoint.updated`, `.enabled`, `.disabled`)
- `delete_endpoint(scope, id)` (audits `inbound_webhook_endpoint.deleted`)
- `enable_endpoint(scope, id)` / `disable_endpoint(scope, id)`
- `reveal_secret(scope, id)` (returns `%{secret, previous_secret, previous_secret_expires_at}`; refuses while impersonating; audits `inbound_webhook_endpoint.secret_revealed`)
- `rotate_secret(scope, id, attrs \\ %{})` (accepts optional pasted `secret` and optional `overlap_hours` defaulting to 24, `0` clears `previous_secret`; refuses while impersonating; audits `inbound_webhook_endpoint.secret_rotated`)
- `endpoint_url(endpoint)` (`GoodBaseWeb.Endpoint.url() <> "/webhooks/in/" <> endpoint.token`)
- `list_events(scope, opts)` (filters: `endpoint_id`, `status`, `event_type`, `since`, `until`, `limit` 1..100 default 50, `after` cursor; returns `%{events: [...], next_after: ...}`)
- `get_event(scope, id)` (preloads `endpoint` and `attempts` ordered oldest first)
- `replay_event(scope, id)` (enqueues `ProcessJob` with `%{"ids" => [id], "manual" => true}`, audits `inbound_webhook_event.replayed`)

- [ ] **Step 1: Write failing tests**

In `apps/goodbase_webhooks/test/goodbase/webhooks/inbound/context_test.exs`:
- Non-superadmin user (even an account Owner) gets `{:error, :unauthorized}` on every read and write function.
- Creating an endpoint without `secret` generates a valid secret matching its verifier; creating with a pasted `secret` stores that secret encrypted; `token` starts with `"whin_"` and cannot be overwritten via `attrs`.
- Updating `name` / `description` / `enabled` works and never changes `token` or `handler`.
- Rotating with default overlap moves current secret to `previous_secret` expiring ~24h ahead; rotating with `overlap_hours: 0` leaves `previous_secret: nil`; rotating with a pasted secret stores that secret; expired `previous_secret` is returned as `nil` by `reveal_secret/2`.
- Impersonating superadmin is refused `create_endpoint`, `reveal_secret`, `rotate_secret`, and auth changes in `update_endpoint`, while allowed to view endpoints/events and disable an endpoint.
- `list_events` filters by `endpoint_id`, `status`, `event_type`, `since`, and cursor-pages cleanly with `limit` and `after`.
- `replay_event` enqueues a manual `webhook_inbound_process` run.
- Audit log (`async: false` test matching `apps/goodbase/test/goodbase/audit_test.exs`): create, update, delete, reveal, rotate, and replay record their exact action names and never include any secret value in audit metadata.
- Account-scoped endpoints (`account_id != nil`, inserted directly via fixture) are excluded from installation-wide `list_endpoints` / `get_endpoint` / `list_events` / `get_event`.

Run: `mix test apps/goodbase_webhooks/test/goodbase/webhooks/inbound/context_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Complete `GoodBase.Webhooks.Inbound` using transactions with `GoodBase.Audit.log/4` inside every write.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 9: Admin UI pages and route macros

**Files:**
- Modify: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/routes.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/inbound/endpoints_live.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/inbound/endpoint_live.ex`
- Modify: `apps/goodbase_webhooks/test/support/webhooks_test_router.ex` (mount `inbound_webhook_admin_routes()` inside `admin_scope`)
- Modify: `apps/goodbase_webhooks/test/support/webhooks_test_api_router.ex` (mount `inbound_webhook_api_routes()`)
- Test: `apps/goodbase_webhooks/test/goodbase_web/webhooks/inbound/pages_test.exs`

**Interfaces:**
- Produces:
  - `GoodBaseWeb.Webhooks.Routes.inbound_webhook_admin_routes/0` (for inside `admin_scope`):
    - `/inbound-webhooks` (`EndpointsLive`, `:index`)
    - `/inbound-webhooks/new` (`EndpointsLive`, `:new`)
    - `/inbound-webhooks/:id` (`EndpointLive`, `:show`)
    - `/inbound-webhooks/:id/edit` (`EndpointLive`, `:edit`)
    - `/inbound-webhooks/:id/events/:event_id` (`EndpointLive`, `:event`)
  - `GoodBaseWeb.Webhooks.Routes.inbound_webhook_api_routes/0` (top-level in `ApiRouter`): the 11 `/api/v1/admin/inbound-webhooks/...` routes piped through `:api_authenticated`.
  - Both LiveViews render inside `<Layouts.admin flash={@flash} current_scope={@current_scope} title="..." active={:inbound_webhooks}>`, use shared components from `DESIGN.md`, use LiveView streams for endpoints and events, and use `LiveFilter` with `offered_filters/1` on `EndpointLive`.

- [ ] **Step 1: Read first**

Read `DESIGN.md`, `apps/goodbase_webhooks/lib/goodbase_web/webhooks/endpoints_live.ex`, `endpoint_live.ex`, `components.ex`, and `apps/goodbase_web/lib/goodbase_web/live/admin/debug_log_live/index.ex`. Reuse existing patterns and components (`<.table>`, `<.editor_dialog>`, `<.confirm_dialog>`, `<.notice>`, `<.button>`, `<.input>`, `<LiveFilter.bar>`).

- [ ] **Step 2: Write failing tests**

In `apps/goodbase_webhooks/test/goodbase_web/webhooks/inbound/pages_test.exs` (`async: false`, setting `:browser_router` to `WebhooksTestWeb.Router`):
- Signed-in non-superadmin gets `404` on `/admin/inbound-webhooks`.
- Superadmin sees the empty state, opens `#inbound-endpoint-form`, selects `"example"`, creates an endpoint with a generated secret, sees the secret once in the secret dialog alongside the copyable `/webhooks/in/whin_...` URL, and after closing the dialog the secret is no longer in the HTML.
- Superadmin creates a second endpoint by pasting a valid `whsec_...` secret; pasting an invalid secret renders a form validation error.
- Superadmin selects a `:configurable` handler in the form and sees the auth type / header fields appear.
- On `EndpointLive`: superadmin can edit name/description, disable/enable, reveal secret, rotate secret (both generate and paste modes), filter events with `LiveFilter` (including ignoring an unoffered URL operator without raising), open an event row to view its payload, sanitized headers, and attempt history, click "Replay" to enqueue a manual run, and delete the endpoint via confirm dialog.
- An endpoint whose handler left the catalog shows an unknown-handler notice without crashing.

Run: `mix test apps/goodbase_webhooks/test/goodbase_web/webhooks/inbound/pages_test.exs` — Expected: FAIL.

- [ ] **Step 3: Implement**

- Add `inbound_webhook_admin_routes/0` and `inbound_webhook_api_routes/0` to `GoodBaseWeb.Webhooks.Routes` (using `scope "/", alias: false` so routes resolve inside any product's `admin_scope` alias).
- Implement `EndpointsLive` and `EndpointLive` inside `<Layouts.admin>`.
- Verify the rendered pages in a real browser (`agent-browser` at 2x viewport) across empty state, endpoint list, create dialog (generate + paste secret), endpoint detail with events, secret reveal/rotate dialog, and event detail drawer. Confirm `apps/goodbase_web/test/goodbase_web/design/` tests still pass.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 10: Superadmin JSON API and OpenAPI schemas

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/inbound/api/{handler_controller,endpoint_controller,endpoint_secret_controller,event_controller,json}.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/inbound/schemas/*.ex` (handler list, endpoint, endpoint list/response/created/request/update, secret response, secret rotate request, event, event list/response, attempt)
- Test: `apps/goodbase_webhooks/test/goodbase_web/webhooks/inbound/api_test.exs`

**Interfaces:** the 11 operations in the spec's "JSON API and CLI" table, each using `use OpenApiSpex.ControllerSpecs`, `use GoodBaseWeb.ApiAccess` with `superadmin: true`, `action_fallback GoodBaseWeb.Webhooks.Api.FallbackController`, and `tags(["Inbound Webhooks"])`.

- [ ] **Step 1: Write failing tests**

In `apps/goodbase_webhooks/test/goodbase_web/webhooks/inbound/api_test.exs` (`async: false`, setting `:api_router` to `WebhooksTestWeb.ApiRouter`):
- Every operation passes `OpenApiSpex.TestAssertions.assert_schema/3` against `GoodBaseWeb.ApiSpec.spec()`.
- Non-superadmin API key (even an account Owner with `api:read` and `api:write`) gets `403` on every route.
- Superadmin read-only key (`api:read`) can list handlers, list/get endpoints, and list/get events, and gets `403` on create, update, delete, secret reveal, secret rotate, and replay.
- `POST /api/v1/admin/inbound-webhooks/endpoints` returns `201` with `secret` and `url` (both generated and pasted secret); `GET` and list responses never contain the secret string.
- `GET /endpoints/{id}/secret` returns current secret (and previous secret + expiry after rotation).
- `POST /endpoints/{id}/secret/rotate` accepts optional `secret` and `overlap_hours` and returns the new secret once.
- `GET /events?endpoint_id=...&status=...&limit=2` filters and paginates with `next_after`.
- `POST /events/{id}/replay` returns `202` with the event and enqueues a manual `webhook_inbound_process` run.
- `GoodBaseWeb.ApiSpec.spec()` contains all 11 paths tagged `"Inbound Webhooks"` with `"superadmin" => true` in `x-access`, and `GoodBaseWeb.ApiAccess.validate_routes()` returns `:ok`.

Run: `mix test apps/goodbase_webhooks/test/goodbase_web/webhooks/inbound/api_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Implement the JSON view, controllers, and OpenAPI schemas following the exact conventions of `apps/goodbase_webhooks/lib/goodbase_web/webhooks/api/` and `schemas/`.

Run: `mix test apps/goodbase_webhooks apps/goodbase_web` — Expected: PASS.

---

### Task 11: CLI commands

**Files:**
- Modify: `clients/cli/src/commands/webhooks.rs`
- Create: `clients/cli/help/{inbound-webhook-handlers,inbound-webhook-endpoints,inbound-webhook-events}.txt`
- Modify: `clients/cli/README.md`
- Test: `clients/cli/src/commands/webhooks.rs` (unit tests) and `clients/cli/tests/api.rs`

**Interfaces:** three new resources in `webhooks::RESOURCES`:
- `inbound-webhook-handlers`: `list` (`GET /admin/inbound-webhooks/handlers`)
- `inbound-webhook-endpoints`: `list`, `get`, `create`, `update`, `delete`, `secret`, `rotate-secret` (`.body()` optional/supported for pasted secret and `overlap_hours`)
- `inbound-webhook-events`: `list` (`.query()`), `get`, `replay` (`POST /admin/inbound-webhooks/events/{id}/replay`)

- [ ] **Step 1: Implement**

- Add the three resources and help files matching the existing `webhook-endpoints` / `webhook-deliveries` / `webhook-event-types` format.
- Add unit tests in `clients/cli/src/commands/webhooks.rs` and an HTTP request test in `clients/cli/tests/api.rs` verifying `inbound-webhook-events replay <id>` sends `POST /api/v1/admin/inbound-webhooks/events/<id>/replay`.
- Temporarily mount both `webhook_api_routes()` and `inbound_webhook_api_routes()` in a scratch config, run `just cli spec && just cli check` to prove `every_operation_in_the_snapshot_has_a_command` passes, then restore `clients/cli/openapi.json` to the upstream snapshot without optional routes.

Run: `just cli check` — Expected: PASS.

---

### Task 12: Opt-in config, docs, removal check, and end-to-end verification

**Files:**
- Modify: `config/config.exs` (commented opt-in lines for inbound webhooks next to the outbound webhooks block)
- Modify: `app/README.md` (add "Inbound webhooks" subsection under "Webhooks")
- Modify: `app/AGENTS.md` (extend "Webhooks" section with inbound rules and note `superadmin: true` under "JSON API")
- Modify: `apps/goodbase_webhooks/README.md`

- [ ] **Step 1: Opt-in config and docs**

- Add the commented opt-in lines in `config/config.exs` (`GoodBase.Webhooks.Inbound` handlers, `:webhook_receiver_plug`, `:admin_nav` entry). Confirm a fresh clone serves `404` on `/webhooks/in/*` and needs no `WEBHOOKS_CLOAK_KEY`.
- Update `app/README.md` with turning inbound webhooks on, writing a handler (Standard Webhooks, generic HMAC, Bearer/Header, custom `verify/3`, `extract_metadata/2`, `handle_challenge/3`), configuring endpoints in `/admin/inbound-webhooks` and the API, secret rotation, replay, and rate limits.
- Update `app/AGENTS.md` and `apps/goodbase_webhooks/README.md`.

- [ ] **Step 2: Prove `apps/goodbase_webhooks` is still removable**

Temporarily move `apps/goodbase_webhooks` out of the tree, comment out the config lines naming it, remove `webhooks` from `clients/cli/src/commands.rs`, and run `mix compile --warnings-as-errors && mix test` from `app/` plus `just cli check`. Expected: PASS. Restore everything. (Not a kept test.)

- [ ] **Step 3: Full quality gate**

Run from `app/`: `mix precommit`
Run from repo root: `just cli check`
Expected: PASS (format, credo, doctor, sobelow, dialyzer, all ExUnit tests, Rust fmt/clippy/tests).

- [ ] **Step 4: End-to-end verification in the running app**

Use the `verify-goodbase` skill with inbound webhooks enabled in a scratch `config/user_app.exs` and scratch routers on a disposable database:

1. Sign in as a superadmin, open `/admin/inbound-webhooks`, create an endpoint for `Example` with a generated secret, and copy its `/webhooks/in/whin_...` URL and secret.
2. POST a Standard Webhooks-signed `"example:ping"` payload to that URL with `curl` and confirm `200`, event listed as `processed` in the UI, and attempt recorded.
3. Re-POST the exact same `webhook-id` and confirm `200` `{"status": "duplicate"}` with no duplicate row.
4. POST with a bad signature and confirm `401`, no new row in the event log, and a `[:goodbase_webhooks, :inbound, :rejected]` entry in `/admin/debug-log`.
5. Rotate the secret in the UI, verify a request signed with the previous secret still succeeds during the overlap window, and click **Replay** on an event to watch a manual attempt record.
6. Repeat list handlers, create endpoint (pasted secret), list events, and replay via `/api/v1/admin/inbound-webhooks/...` with a superadmin API key, and confirm a non-superadmin key gets `403`.

Save screenshots and request logs under `.verify/goodbase/`.
