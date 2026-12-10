# Webhooks App Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `apps/goodbase_webhooks`, an optional fourth upstream app. A product declares event types and emits them in its own transactions. Each account manages endpoints from a settings page, the JSON API, and optional MCP tools. The app delivers signed events with retries per endpoint, a delivery log, and redelivery.

**Architecture:** An outbox in Postgres. `GoodBase.Webhooks.emit/4` writes the event, one delivery row for each subscribed endpoint, and a pgflow job, all in the caller's transaction. `DeliverJob` leases each delivery, checks the URL, signs it per Standard Webhooks, POSTs it with Req, records an attempt, and schedules the next attempt with `PgFlow.enqueue_at/3`. A sweep and a retention job run on cron. The app connects to goodbase only through existing config hooks: the permission feature, the notification source, `dashboard_nav`, route macros the product's routers call, and MCP components. Secrets are encrypted with Cloak.

**Tech Stack:** Elixir, Ecto, PostgreSQL, pgflow, Req, `cloak_ecto ~> 1.3`, Phoenix LiveView, LiveFilter, OpenApiSpex, `arbor_mcp` (through `:goodbase`), ExUnit, Bandit (test receiver), Rust (CLI).

**Spec:** `docs/superpowers/specs/2026-12-10-webhooks-app-design.md`. Read it first. Where this plan and the spec disagree, the spec wins; stop and report the conflict.

**Reference code in this repo.** Notifications is the model for the catalog, the delivery job, the sweep and retention (`apps/goodbase/lib/goodbase/notifications/`, migration `20261208214731_compile_notification_jobs.exs`). Routines is the model for an optional app: its mix project, its supervisor that starts workers, its test helper, and its MCP server (`apps/goodbase_routines`). `GoodBaseWeb.Api.V1.NotificationController` is the model for an API controller with paging. `GoodBaseWeb.Admin.DebugLogLive.Index` is the model for LiveFilter.

## Global Constraints

- All paths are under `app/` unless they start with `clients/` or `docs/`. Run mix commands from `app/`.
- `apps/goodbase` and `apps/goodbase_web` never name a `GoodBase.Webhooks` or `GoodBaseWeb.Webhooks` module and never read `:goodbase_webhooks` config. This plan changes no file in either app. If a task seems to need a change there, stop and report it.
- `apps/goodbase_webhooks` depends at runtime on `:goodbase`, `:goodbase_web` and `:cloak_ecto`.
- Exact names, which the spec fixes: permissions `webhooks:view` and `webhooks:manage` (both default to `[:admin]`), feature key `"webhooks"`; notification kind `webhooks:endpoint_disabled`; tables `webhook_endpoints`, `webhook_events`, `webhook_deliveries`, `webhook_attempts`; pgflow queues `webhook_deliver`, `webhook_sweep`, `webhook_retention`; the API paths and MCP tool names in the spec's tables.
- Every write goes through a `GoodBase.Webhooks` function that takes a scope and runs `Authorization.permission_transaction/3`. LiveViews, controllers and MCP tools never touch `Repo` or the schemas directly.
- Signing secrets never appear in logs, telemetry metadata, audit metadata, `inspect` output, or any response except those the spec lists: the API's create, reveal and rotate responses, the reveal and rotate dialogs on the page, and the `create_webhook_endpoint` MCP result.
- HTTP goes through Req only.
- Plain Ecto migrations in `apps/goodbase_webhooks/priv/repo/migrations`, with timestamps after the latest one in any app (`20261210100000` in routines). Use `mix ecto.gen.migration` from `apps/goodbase_webhooks`.
- Follow `app/AGENTS.md` and `DESIGN.md`. Keep moduledocs, `@doc` and `@spec` on public functions (`doctor` requires them).
- Do not commit. The owner commits.
- Finish with `mix precommit` and `just cli check` passing.

## Review Focus

- **Rollback:** `emit` inside a transaction that rolls back leaves no event, no delivery and no pgflow run. Pinned in Task 3.
- **Endpoints are independent:** two endpoints on one type get two delivery rows, and a failure on one never moves the other's `next_attempt_at`. These were eventrelay's two shared-row bugs. Pinned in Tasks 3 and 5.
- **Signed bytes equal sent bytes:** the signature verifies against the body the receiver actually got, checked with the Standard Webhooks reference vector. Pinned in Tasks 4 and 5.
- **SSRF:** no connection ever reaches a private, loopback, link-local or metadata address, even when DNS changes between save and send, and redirects are never followed. Pinned in Tasks 4 and 5.
- **Secret exposure:** a read-scope API key, an MCP read tool, `rotate_webhook_secret` over MCP, an impersonating admin, and the debug log never get a secret. Pinned in Tasks 7, 9 and 10.
- **Cross-account access:** an endpoint or delivery id from another account is 404 over the API and an error over MCP, and never gets a delivery. Pinned in Tasks 3, 9 and 10.
- **Concurrent runs:** two `DeliverJob` runs for the same delivery send one attempt. Pinned in Task 5.
- **The app is deleted:** `goodbase` and `goodbase_web` still compile and pass their tests. Checked in Task 12.

---

### Task 1: Scaffold the app, the catalog and the example source

**Files:**
- Create: `apps/goodbase_webhooks/{mix.exs,.formatter.exs,README.md,test/test_helper.exs}`
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks.ex` (moduledoc only for now)
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/{application,supervisor,source,event_type,catalog,permissions,example}.ex`
- Modify: `config/config.exs` (`config :goodbase_webhooks, ecto_repos: [GoodBase.Repo]`, active), `config/dev.exs` and `config/test.exs` (example source, `allow_hosts`)
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/catalog_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Webhooks.Source` behaviour: `key/0`, `name/0`, `types/0 :: [EventType.t()]`.
  - `%GoodBase.Webhooks.EventType{name, label, description, sample}`, all enforced.
  - `GoodBase.Webhooks.Catalog`: `sources/0`, `grouped/0`, `all/0`, `names/0`, `type?/1`, `fetch/1`, `fetch!/1`, `validate!/0`, and `matches?(event_types :: [String.t()], type :: String.t()) :: boolean()` for exact and `"<source>:*"` matching. Config is read on every call, as `GoodBase.Notifications.Catalog` does.
  - `GoodBase.Webhooks.Permissions`, a `GoodBase.Authorization.Feature`.
  - `GoodBase.Webhooks.Example`, a source with `example:ping` and `example:order_paid`.

- [ ] **Step 1: Scaffold**

Copy `apps/goodbase_routines/mix.exs` and change the app to `:goodbase_webhooks` and the mod to `{GoodBase.Webhooks.Application, []}`. Remove the duplicated `elixirc_paths` line while you're there. Deps:

```elixir
{:goodbase, in_umbrella: true},
{:goodbase_web, in_umbrella: true},
{:cloak_ecto, "~> 1.3"},
{:bandit, ">= 0.0.0", only: :test}  # drop if goodbase_web already brings it into test
```

The routines aliases (`setup`, `ecto.migrate` with both migration paths, `test`) carry over, plus the routines migrations path so a fresh test database has every table. `.formatter.exs` has `import_deps: [:goodbase, :goodbase_web, :phoenix, :ecto]`, so `access`, `operation`, `tool` and the rest format without parentheses.

`test_helper.exs` follows routines' version: start `:goodbase_web`, set the sandbox, and add `GoodBase.Webhooks.Permissions` and `GoodBase.AuthorizationFixtures.FixtureFeature` to the authorization features, and `GoodBase.Webhooks.NotificationSource` to the notification sources once Task 6 adds it. Add each only when it is not already present, since the umbrella runs every app's tests in one VM.

Run: `mix deps.get && mix compile` — Expected: compiles. If Cloak's deps conflict with the lockfile, stop and report the conflict.

- [ ] **Step 2: Write failing catalog tests**

```elixir
test "matches?/2 matches exact names and whole sources only" do
  assert Catalog.matches?(["orders:*"], "orders:paid")
  refute Catalog.matches?(["orders:*"], "order:paid")
  refute Catalog.matches?(["orders:*"], "ordersx:paid")
  assert Catalog.matches?(["example:ping"], "example:ping")
  refute Catalog.matches?(["example:ping"], "example:pingx")
end

test "validate!/0 raises on a bad source" do
  # One case per rule, each with a small source module defined in the test file:
  # a duplicate name, a name without the source's prefix, a bad name format,
  # a sample with atom keys, a sample that does not encode to JSON.
end

test "the example source is listed in test" do
  assert Catalog.type?("example:ping")
end
```

Set the sources with `Application.put_env` around each raising case (`async: false`) and restore them in `on_exit`.

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 3: Implement**

- Port the shape of `GoodBase.Notifications.Catalog`, without channels or deliveries. `sources/0` reads `config :goodbase_webhooks, GoodBase.Webhooks, sources: [...]` (default `[]`).
- `Permissions` follows `GoodBase.Routines.Permissions`, with the spec's two permissions and descriptions.
- `Application.start/2` calls `Catalog.validate!()` and then starts `GoodBase.Webhooks.Supervisor`. The supervisor is empty for now; Task 2 adds the vault and Task 6 adds the workers.
- In `config/dev.exs` and `config/test.exs`: `config :goodbase_webhooks, GoodBase.Webhooks, sources: [GoodBase.Webhooks.Example], allow_hosts: ["localhost", "127.0.0.1"]`.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---
### Task 2: Tables, schemas and the vault

**Files:**
- Create: `apps/goodbase_webhooks/priv/repo/migrations/<ts>_create_webhooks.exs`
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/{vault,encrypted_binary,endpoint,event,delivery,attempt}.ex`
- Modify: `config/dev.exs`, `config/test.exs` (fixed vault keys), `config/runtime.exs` (vault key from `WEBHOOKS_CLOAK_KEY`, commented out with the other opt-in lines; see Task 12)
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/endpoint_test.exs`

**Interfaces:**
- Produces: the four schemas with the spec's columns and indexes. `Endpoint.changeset/2` casts `url`, `description`, `event_types` and `enabled`. `account_id`, the secret fields and the `disabled_*` fields are set in code, never cast. `Endpoint.new_secret/0 :: String.t()` returns `"whsec_" <> base64(32 random bytes)`.

- [ ] **Step 1: Write failing tests**

- A saved endpoint's `secret` round-trips. The raw `secret` column, read with `Repo.query!("SELECT secret FROM webhook_endpoints ...")`, does not contain the plaintext.
- `inspect(endpoint)` does not contain the secret (`redact: true`).
- The changeset requires `url` and a non-empty `event_types`, rejects a type that matches no catalog type and is not a `"<source>:*"` for a known source, and rejects more than `max_endpoints` (20) for one account. Test with a config of 2. The URL check itself comes in Task 4; until then the changeset only requires a parseable URL.
- The unique index rejects a second delivery for the same (`event_id`, `endpoint_id`).

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 2: Implement**

- The migration has one table per spec row, foreign keys with `on_delete: :delete_all`, the spec's indexes including the partial pending index, and a check constraint `cardinality(event_types) > 0`. Status and reason columns are strings mapped to `Ecto.Enum`.
- `Vault` uses `Cloak.Vault, otp_app: :goodbase_webhooks`. Add it to the supervisor's children before anything that reads secrets.
- `config/test.exs` and `config/dev.exs` set `GoodBase.Webhooks.Vault` ciphers with fixed, obviously non-production keys. Generate each with `:crypto.strong_rand_bytes(32) |> Base.encode64()` once and paste the result.
- In `runtime.exs`, for `config_env() == :prod`, read `WEBHOOKS_CLOAK_KEY` and raise a clear error when it is unset. Wrap this in the same commented-out block as the other opt-in lines, so a product that hasn't turned webhooks on needs no key. Without a configured key the vault has no cipher and every encrypt raises, so secrets are never stored in plain text.

Run: `mix ecto.migrate && mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 3: Emitting

**Files:**
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/deliver_job.ex` (`use PgFlow.Job` with `run/1` returning `%{}`; Task 5 fills it in)
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/emit_test.exs`
- Create: `apps/goodbase_webhooks/test/support/webhooks_fixtures.ex` (`endpoint_fixture(account, attrs)`, which inserts directly for tests only)

**Interfaces:**
- Produces: `GoodBase.Webhooks.emit(account_id, type, data, opts \\ []) :: {:ok, Event.t() | nil} | {:error, :payload_too_large}`, as in the spec's "Emitting".

- [ ] **Step 1: Write failing tests**

```elixir
test "a rolled-back emit leaves nothing", %{account: account} do
  endpoint_fixture(account, event_types: ["example:ping"])

  Repo.transaction(fn ->
    {:ok, %Event{}} = Webhooks.emit(account.id, "example:ping", %{"n" => 1})
    Repo.rollback(:nope)
  end)

  assert Repo.aggregate(Event, :count) == 0
  assert Repo.aggregate(Delivery, :count) == 0
  assert Repo.aggregate(from(r in "runs", prefix: "pgflow"), :count) == 0
end
```

Other tests:
- Two subscribed endpoints and one unsubscribed endpoint give two deliveries.
- A disabled endpoint gets none.
- An endpoint in another account subscribed to the same type gets none.
- `"example:*"` matches.
- With no subscribers, `emit` returns `{:ok, nil}` and inserts no event.
- An unknown type raises `ArgumentError`.
- A body over 256 KB returns `{:error, :payload_too_large}`.
- `data` with atom keys raises `ArgumentError`.
- The stored `body` decodes to `%{"id", "type", "occurred_at", "account", "data"}`, where `id` equals the event id and `account` equals the account slug.
- One pgflow run for `webhook_deliver` holds every delivery id.

Read the pgflow runs table the way `apps/goodbase/test/goodbase/audit_test.exs` does.

Run: `mix test apps/goodbase_webhooks/test/goodbase/webhooks/emit_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

Build the body once with `Jason.encode!/1` and store it as text. Insert deliveries with `Repo.insert_all`, setting `next_attempt_at` to now. Enqueue with `PgFlow.enqueue(DeliverJob, %{"ids" => ids})`, as `Notifications.notify/4` does. `emit` works inside a transaction and outside one: wrap it in `Repo.transaction/1`, which nests. The job's compiled pgflow definition comes in Task 6; the test database needs it before `enqueue` works, so add the compile migration's `webhook_deliver` part now if `enqueue` fails without it.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 4: Signature, URL guard and retry schedule

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/{signature,url_guard,schedule}.ex`
- Modify: `endpoint.ex` (the changeset calls `UrlGuard.check/1`)
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/{signature,url_guard,schedule}_test.exs`

**Interfaces:**
- Produces:
  - `Signature.header(secrets :: [String.t()], id, timestamp :: integer(), body :: binary()) :: String.t()` returns space-separated `v1,<sig>` values.
  - `Signature.verify(header, secret, id, timestamp, body) :: boolean()` is for tests and the README example.
  - `UrlGuard.check(url, opts \\ []) :: {:ok, %{uri: URI.t(), address: :inet.ip_address()}} | {:error, :scheme | :userinfo | :too_long | :unresolvable | :address_not_allowed}`. `opts[:resolver]` defaults to a function over `:inet.getaddrs/2` for `:inet` and `:inet6`, and tests stub it.
  - `Schedule.next_delay(attempt_count :: pos_integer(), retry_after :: nil | String.t(), now :: DateTime.t()) :: {:retry, seconds} | :give_up`.

- [ ] **Step 1: Write failing tests**

- Signature: use the Standard Webhooks reference test vector (secret `whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw`, msg id `msg_p5jXN8AQM9LWM0D4loKWxJek`, timestamp `1614265330`, body `{"test": 2432232314}`, expected `v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE=`). Check these values against the spec repository (`standard-webhooks/standard-webhooks`, `libraries/` tests) before pasting them. With two secrets the header has two space-separated signatures, and each one verifies on its own.
- UrlGuard refuses: `http://example.com` (scheme), `https://u:p@example.com`, `https://127.0.0.1`, `https://10.1.2.3`, `https://172.16.0.1`, `https://192.168.1.1`, `https://169.254.169.254`, `https://100.64.0.1`, `https://0.0.0.0`, `https://[::1]`, `https://[fe80::1]`, `https://[fc00::1]`, `https://[::ffff:10.0.0.1]`, `https://224.0.0.1`, and a host whose stubbed resolver returns one public and one private address. It accepts `https://93.184.215.14` and a host that resolves to a public address. With `allow_hosts: ["localhost"]` it accepts `http://localhost:4001` and skips the address check for it.
- Schedule: attempts 1 to 7 give 5, 300, 1800, 7200, 18000, 36000 and 36000 seconds, each within ±10%, and attempt 8 gives `:give_up`. `Retry-After: 120` on attempt 2 keeps about 300, `"3600"` gives 3600, an HTTP date 2 hours ahead gives about 7200, `"999999"` is capped at 36000, and garbage is ignored.

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 2: Implement**

- Signature: `:crypto.mac(:hmac, :sha256, key, "#{id}.#{ts}.#{body}") |> Base.encode64()`, where `key` is `Base.decode64!` of the part after `whsec_`. Compare with `Plug.Crypto.secure_compare/2`.
- UrlGuard: parse ranges with `:inet.parse_address/1`. Check IPv4-mapped IPv6 by mapping it back to IPv4. Every resolved address must pass.
- `Endpoint.changeset/2` puts `UrlGuard.check/1`'s error on `url` with a message a person can act on, such as "must be a public https URL". The `allow_hosts` config comes from `Application.get_env` at call time.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 5: Sending and the delivery job

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/sender.ex`
- Modify: `deliver_job.ex`, `webhooks.ex` (`disable_endpoint/3`, internal, with no scope)
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/deliver_job_test.exs`
- Create: `apps/goodbase_webhooks/test/support/receiver.ex`, a Bandit server on a random port with a plug that answers from a script the test sets and sends each request (headers and raw body) to the test pid

**Interfaces:**
- Produces:
  - `Sender.send(endpoint, event, opts) :: %{status_code: integer() | nil, duration_ms: integer(), error: String.t() | nil, response_body: String.t() | nil, retry_after: String.t() | nil}`.
  - `DeliverJob.run(%{"ids" => ids} | %{"ids" => [id], "manual" => true}) :: map()` returns outcome counts.
- Consumes: `UrlGuard`, `Signature`, `Schedule`.

- [ ] **Step 1: Write failing tests**

Each test emits to an endpoint at `http://localhost:<port>`, then calls `DeliverJob.run/1` directly, since PgFlow isn't started in test. Stub `PgFlow.enqueue_at/3` with Mimic (`Mimic.copy(PgFlow)` in the test helper) to capture the scheduled time.

- 200: the delivery is `succeeded` with `delivered_at` set and one attempt with `status_code: 200`. The received headers carry `webhook-id` equal to the event id, and `webhook-signature` verifies against the received raw body with the endpoint's secret.
- 500: the delivery stays `pending` with `attempt_count: 1` and `next_attempt_at` about 5 s ahead, `enqueue_at` is called with that time, and the endpoint's `failing_since` is set.
- `Retry-After: 3600` on a 503: `next_attempt_at` is about 3600 s ahead.
- 410: the delivery is `failed`, the endpoint is disabled with reason `gone`, and a member with `webhooks:manage` gets a `webhooks:endpoint_disabled` notification while a member with only `webhooks:view` does not. Notifications land after Task 6 adds the source; write the assertion now and expect it to fail until then.
- 302 with a `location` header: the attempt is recorded as 302 and the delivery is not followed and not succeeded.
- A receiver that sleeps past a test-configured `receive_timeout` of 200 ms: the attempt has an `error` and no status code.
- The eighth failure: `failed`, and `enqueue_at` is not called.
- Two endpoints on one event, one answering 500 and one answering 200: the second's delivery succeeds, and its row never gets a `next_attempt_at` in the future.
- A disabled endpoint: no request is sent and the delivery stays pending.
- Lease: set `lease_until` in the future on a delivery and run the job; no request is sent. Then set it in the past; the request is sent.
- `failing_since` 6 days old and another failure: the endpoint is disabled with reason `failing`.
- Manual: a `failed` delivery run with `"manual" => true` sends one request, records `manual: true`, leaves `attempt_count` unchanged, and schedules nothing on failure.
- DNS rebinding: an endpoint saved while the stubbed resolver returns a public address, with the resolver switched to `10.0.0.1` before the job runs, gets an attempt with `error: "address_not_allowed"` and no connection. Make the receiver assert that it got nothing.
- The response body is stored up to 4 KB.

Run: `mix test apps/goodbase_webhooks/test/goodbase/webhooks/deliver_job_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

- `Sender` calls `UrlGuard.check/1`, then `Req.post/2` with the spec's options and `retry: false`, `redirect: false` and `decode_body: false`. It connects to the checked address while sending the original host. Work out how with Finch and Mint, as the spec's "Left to the builder" says. One way is to rewrite the URL's host to the IP and pass `headers: [{"host", host}]` and `connect_options: [hostname: host]` for SNI and verification; confirm that Mint honours this before relying on it. Timeouts come from config, so the test can shorten them. It measures `duration_ms` with `System.monotonic_time/0`.
- `DeliverJob.run/1` follows the spec's three steps: lease with one `update_all` that returns the rows, send, then record the attempt and update the delivery and endpoint in one transaction. It never raises for a delivery outcome. Set `Logger.metadata(request_id: event_id)` per delivery, and emit the `[:goodbase_webhooks, :webhooks, :attempt, :stop]` telemetry event with the spec's metadata only.
- `disable_endpoint(endpoint, reason)` sets the `disabled_*` fields and, for `:gone` and `:failing`, calls `Notifications.notify(account_id, "webhooks:endpoint_disabled", member_user_ids, params: ...)` in the same transaction. `notify/4` drops members without the kind's permission.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS, except the notification assertion until Task 6.

---

### Task 6: Notification source, workers, sweep and retention

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/{notification_source,sweep,sweep_job,retention,retention_job}.ex`
- Create: `apps/goodbase_webhooks/priv/repo/migrations/<ts>_compile_webhook_jobs.exs` (modelled on `20261208214731_compile_notification_jobs.exs`)
- Modify: `supervisor.ex` (worker task, as `GoodBase.Routines.Supervisor` does), `test/test_helper.exs` (notification source)
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/{notification_source,sweep,retention}_test.exs`

**Interfaces:**
- Produces: `NotificationSource` (key `"webhooks"`, kind `webhooks:endpoint_disabled`, permission `webhooks:manage`, defaults `in_app: :immediate, email: :immediate`). `Sweep.run/0` and `Retention.run/0` return counts.
- Consumes: `GoodBase.Notifications.RunLock.run/2`.

- [ ] **Step 1: Write failing tests**

- `render/2` links to `/dashboard/accounts/<slug>/webhooks/<endpoint_id>` for a reader with `webhooks:view`. It returns `path: nil` when the endpoint is deleted or the reader lacks the permission, and it does not raise on params missing `reason`.
- Sweep enqueues a pending delivery whose `next_attempt_at` is 2 minutes past and whose lease is free. It skips one 30 seconds past, one with a live lease, and one whose endpoint is disabled, and it enqueues at most 500 per run.
- Retention deletes a 31-day-old event with its deliveries and attempts, and keeps a 29-day-old one.
- The Task 5 notification assertion now passes.

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 2: Implement**

- The jobs mirror the notification ones: `DeliverJob` uses `queue: :webhook_deliver, max_attempts: 3, base_delay: 10, timeout: 120`; `SweepJob` uses `cron: "* * * * *"` and runs under `RunLock.run("webhook_sweep", ...)`; `RetentionJob` runs daily at `"45 3 * * *"`.
- The compile migration creates the three flows and steps and installs the two cron schedules where pg_cron exists, plus the same seven-day run-history prune the notification migration installs. Its `down` removes them.
- The supervisor's worker task calls `PgFlow.start_worker/2` for the three jobs only when `config :goodbase, PgFlow` is a list, logging failures without raising.

Run: `mix ecto.migrate && mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 7: The context for endpoints and deliveries

**Files:**
- Modify: `apps/goodbase_webhooks/lib/goodbase/webhooks.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/release.ex` (`reencrypt/0`), `apps/goodbase_webhooks/lib/mix/tasks/goodbase_webhooks.reencrypt.ex`
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/endpoints_test.exs`, `deliveries_test.exs`

**Interfaces:** every function takes a `Scope` first. Reads need `webhooks:view` and writes need `webhooks:manage`; failures are `{:error, :unauthorized}` and another account's id is `{:error, :not_found}`.

- `list_endpoints(scope)`, `get_endpoint(scope, id)`
- `create_endpoint(scope, attrs) :: {:ok, Endpoint.t()} | {:error, Ecto.Changeset.t() | :unauthorized}`. The returned struct carries the plaintext secret; callers decide whether to show it.
- `update_endpoint(scope, id, attrs)`, which handles `enabled` through `enable_endpoint/2` and `disable_endpoint/2`
- `delete_endpoint(scope, id)`
- `enable_endpoint(scope, id)`, which requeues pending deliveries in batches of 500, and `disable_endpoint(scope, id)` with reason `manual`
- `reveal_secret(scope, id) :: {:ok, %{secret: String.t(), previous_secret: String.t() | nil, previous_secret_expires_at: DateTime.t() | nil}}`
- `rotate_secret(scope, id) :: {:ok, Endpoint.t()}` with the new secret on the struct
- `send_test(scope, endpoint_id, type) :: {:ok, Delivery.t()} | {:error, :endpoint_disabled | ...}`
- `list_deliveries(scope, opts)` with `endpoint_id`, `status`, `event_type`, `since`, `limit` (1 to 100, default 50) and `after`, newest first
- `get_delivery(scope, id)` preloads the event and its attempts, oldest attempt first
- `redeliver(scope, id) :: {:ok, Delivery.t()} | {:error, :endpoint_disabled | ...}`, which enqueues `%{"ids" => [id], "manual" => true}`

- [ ] **Step 1: Write failing tests**

- Every write as a member holding only `webhooks:view` returns `{:error, :unauthorized}` and changes nothing. Use `member_with_custom_role/1` from `GoodBase.AuthorizationFixtures`.
- Every function given an id from another account returns `{:error, :not_found}`.
- An impersonating admin's scope is refused `create_endpoint`, a URL change in `update_endpoint`, `reveal_secret` and `rotate_secret`, but may change `description` and disable an endpoint. Build the scope with `GoodBase.Accounts.Impersonation` the way `apps/goodbase/test` does.
- Rotation: after one rotate, `reveal_secret` returns the new secret plus the old one with an expiry about 24 hours ahead. After a second rotate, the previous secret is the one from the first rotation. After the expiry, `previous_secret` is nil and the next delivery's header holds one signature.
- `enable_endpoint` clears `disabled_*` and `failing_since` and enqueues pending deliveries with `next_attempt_at` set to now.
- `send_test` delivers to that endpoint even if it isn't subscribed, uses the type's `sample`, marks the event `test: true`, and is refused for a disabled endpoint. A type outside the catalog is a changeset-style error, not a raise.
- `redeliver` on a disabled endpoint returns `{:error, :endpoint_disabled}`.
- `list_deliveries` filters and pages correctly. Create three deliveries, page with `limit: 2`, and assert that the second page holds the third delivery and no `next_after`.
- Each write records its audit action from the spec. With audit config unset, as in test, assert the `audit_deliver` run in `pgflow.runs`, following `apps/goodbase/test/goodbase/audit_test.exs`, in one `async: false` test that covers create, reveal and rotate. Audit metadata never holds the secret.
- `Release.reencrypt/0` rewrites every endpoint's secrets under the default cipher. Set two ciphers in the test, with the new one as default, and check that the raw column's tag changed and the secret still decrypts.

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 2: Implement**

Writes run in `Authorization.permission_transaction(scope, "webhooks:manage", fn resolved -> ... end)` and call `GoodBase.Audit.log/4` inside. Reads use `Authorization.can?/2` on a loaded scope and filter by `scope.account.id`. Impersonation refusals check `Scope.impersonating?/1` before the transaction. Member ids for `disable_endpoint/2` in Task 5 come from a query on account users in the context; nothing in goodbase needs to change.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 8: Settings pages and route macros

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/routes.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/{endpoints_live,endpoint_live}.ex`
- Create: `apps/goodbase_webhooks/test/support/webhooks_web/{router,api_router}.ex`, test routers that call the macros, modelled on `apps/goodbase_web/test/support/user_app_web/`
- Test: `apps/goodbase_webhooks/test/goodbase_web/webhooks/{endpoints_live,endpoint_live}_test.exs`

**Interfaces:**
- Produces: `GoodBaseWeb.Webhooks.Routes.webhook_routes/0`, which goes inside `account_scope`, and `webhook_api_routes/0`, which goes at the top level of an API router. Page routes are `/webhooks`, `/webhooks/:id` and `/webhooks/:id/deliveries/:delivery_id`.

- [ ] **Step 1: Read first**

Read `DESIGN.md`, `GoodBaseWeb.AccountUsersLive` (an account page with dialogs and permission-gated controls), `GoodBaseWeb.ApiKeysLive` (a secret shown once with a copy button), and `GoodBaseWeb.Admin.DebugLogLive.Index` (LiveFilter). Use only the shared components DESIGN.md lists.

- [ ] **Step 2: Write failing tests**

Set `:browser_router` to the test router with `async: false`, restoring it on exit.

- A member without `webhooks:view` is redirected from `/webhooks`. A member with only `webhooks:view` sees the endpoints table and the deliveries log but no add, edit, delete, reveal, rotate, test or redeliver buttons.
- An admin creates an endpoint through `#webhook-endpoint-form`. The secret dialog shows the secret once, and the page after closing it does not contain it.
- A private URL shows the `url` error in the form.
- A forged `"rotate"` event from a view-only member returns an error flash and leaves the secret unchanged.
- The LiveFilter bar filters deliveries by status, and the URL carries the filter. An operator the config does not offer is ignored without raising, following `offered_filters/1` in the reference.
- Selecting a delivery patches to its URL and shows each attempt, and "Redeliver" queues a manual attempt.
- "Send test event" with `example:ping` creates a test delivery shown with the "Test" chip.

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 3: Implement**

- `webhook_routes/0` expands to the `live` routes under a scope that keeps the module names absolute, so `GoodBaseWeb.Webhooks.EndpointsLive` resolves whatever alias the product's `account_scope` has. Settle whether `alias: false` works on the scope inside a `live_session` (the spec's open question); the test router's `account_scope` alias proves it.
- `webhook_api_routes/0` expands to `scope "/api/v1", GoodBaseWeb.Webhooks.Api do pipe_through :api_authenticated ... end` with the twelve routes in the spec's table.
- Pages gate with `on_mount {GoodBaseWeb.UserAuth, {:require_permission, "webhooks:view"}}` and assign `active_nav: :webhooks`. They use streams for endpoints and deliveries.
- Inspect the pages rendered in a browser at the default, empty, disabled-endpoint, failed-delivery and secret-dialog states before calling the task done (`app/AGENTS.md`). The design tests in `apps/goodbase_web/test/goodbase_web/design/` must still pass.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 9: JSON API

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/api/{event_type,endpoint,endpoint_secret,delivery}_controller.ex`
- Create: `apps/goodbase_webhooks/lib/goodbase_web/webhooks/schemas/*.ex` (request and response schemas)
- Test: `apps/goodbase_webhooks/test/goodbase_web/webhooks/api_test.exs`

**Interfaces:** the twelve operations, scopes and permissions in the spec's "JSON API" table. Errors go through `GoodBaseWeb.FallbackController`; the spec fixes 409 for `:endpoint_disabled`, so add a fallback clause in the webhooks controllers, not in goodbase_web.

- [ ] **Step 1: Write failing tests**

Set `:api_router` to the test API router (`async: false`).

- Each operation returns a body that passes `OpenApiSpex.TestAssertions.assert_schema/3` against its response schema, using `GoodBaseWeb.ApiSpec.spec()`.
- `GET /webhook-endpoints/{id}/secret` with a read-only key returns 403, and with a write key returns the secret.
- `POST /webhook-endpoints` returns 201 with `secret`; `GET` on the same id does not contain the secret string anywhere in the body.
- A private URL returns 422 with an error on `url`.
- Another account's endpoint id and delivery id return 404 on every route that takes one.
- A member without `webhooks:manage` gets 403 on each write.
- `/test` and `/redeliver` return 202, and on a disabled endpoint 409.
- `GET /webhook-deliveries?limit=2` returns `next_after`, and following it returns the rest.
- `GoodBaseWeb.ApiSpec.spec()` holds the twelve paths with the `Webhooks` tag and their `x-access`.

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 2: Implement**

Follow `GoodBaseWeb.Api.V1.NotificationController` for paging and `NotificationPreferenceController` for `operation`, `access` and the fallback. Controllers call only `GoodBase.Webhooks`, passing `conn.assigns.current_scope`.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS. Also run `mix test apps/goodbase_web` to confirm `ApiAccess.validate_routes/1` accepts the mounted routes.

---

### Task 10: MCP tools

**Files:**
- Create: `apps/goodbase_webhooks/lib/goodbase/webhooks/mcp/{endpoint_tools,delivery_tools,server}.ex`
- Test: `apps/goodbase_webhooks/test/goodbase/webhooks/mcp_tools_test.exs`

**Interfaces:** the eleven tools in the spec's "MCP tools" table. `GoodBase.Webhooks.MCP.Server` uses `GoodBase.MCP.Server` with `name: "goodbase-webhooks"`, `version: "0.1.0"` and both components, and its instructions say to call `list_webhook_endpoints` first and to poll `get_webhook_delivery` after `send_test_webhook` and `redeliver_webhook`.

- [ ] **Step 1: Write failing tests**

Follow `apps/goodbase_routines/test/goodbase/routines/mcp_tools_test.exs`: `use GoodBaseWeb.MCPCase, async: false` with `GoodBase.MCPEnv.put_mcp_server(GoodBase.Webhooks.MCP.Server)` in `setup_all`.

- `tools/list` holds the eleven tools and `whoami`; the read tools carry `readOnlyHint` and `delete_webhook_endpoint` carries `destructiveHint`.
- `create_webhook_endpoint` returns a `secret`. The JSON of every result from `get_webhook_endpoint`, `list_webhook_endpoints` and `rotate_webhook_secret` does not contain the endpoint's current or previous secret string.
- A Member with only `webhooks:view` can list and get but gets `-32003` on each write tool, and nothing changes.
- Another account's endpoint id returns a tool error and no data.
- `get_webhook_delivery` returns attempts with the response body under the field the spec names as untrusted receiver output.
- `send_test_webhook` returns a delivery id that `get_webhook_delivery` finds.
- `GoodBase.MCP.Policy.build(GoodBase.Webhooks.MCP.Server)` returns an error naming `webhooks:view` when the feature is removed from the catalog. Restore it on exit.
- A server listing only `DeliveryTools` (a small test server module) serves three tools plus `whoami`.

Run: `mix test apps/goodbase_webhooks` — Expected: FAIL.

- [ ] **Step 2: Implement**

Read `GoodBase.MCP.Context.current().scope` inside each `run` and call the `GoodBase.Webhooks` functions. Return results with `GoodBase.MCP.Result`. Map `{:error, :unauthorized}` and `{:error, :not_found}` to tool errors the way routines does, and changeset errors to a tool error listing the fields.

Run: `mix test apps/goodbase_webhooks` — Expected: PASS.

---

### Task 11: CLI commands

**Files:**
- Create: `clients/cli/src/commands/webhooks.rs`, `clients/cli/help/{webhook-endpoints,webhook-deliveries,webhook-event-types}.txt` (match the existing help file names and layout)
- Modify: `clients/cli/src/commands.rs` (`pub mod webhooks;` and chain `webhooks::RESOURCES` between `base` and `app` in `all()`), `clients/cli/README.md` (a short "Webhooks" paragraph)
- Test: `clients/cli/tests/api.rs` (one request test)

- [ ] **Step 1: Read first**

Read `clients/cli/README.md`, `src/commands.rs` and `src/commands/base.rs` to learn the `Resource` and operation table shape, how path parameters and bodies are declared, and how help files are found.

- [ ] **Step 2: Implement**

Three resources: `webhook-endpoints` (list, get, create, update, delete, secret, rotate-secret, test), `webhook-deliveries` (list, get, redeliver) and `webhook-event-types` (list). Paths match the spec's table without the `/api/v1` prefix.

Add one test in `tests/api.rs` modelled on the existing ones: `webhook-deliveries redeliver <id>` sends `POST /api/v1/webhook-deliveries/<id>/redeliver` with the key.

To check coverage once, not as a kept change: mount the routes in a scratch config, run `just cli spec`, run `just cli check` and confirm `every_operation_in_the_snapshot_has_a_command` passes, then restore the upstream `openapi.json` so the committed snapshot stays without webhook routes.

Run: `just cli check` — Expected: PASS.

---

### Task 12: Opt-in config, docs, removal and verification

**Files:**
- Modify: `config/config.exs`, `config/runtime.exs` (commented opt-in lines from the spec's "Turning it on" and "Signing secrets")
- Modify: `README.md`, `AGENTS.md` (both in `app/`), root `AGENTS.md`
- Modify: `apps/goodbase_webhooks/README.md`

- [ ] **Step 1: Opt-in config**

Add the commented lines from the spec next to the routines ones. A fresh clone serves no webhook pages, routes or tools, and needs no `WEBHOOKS_CLOAK_KEY`.

- [ ] **Step 2: Docs**

- `app/README.md` gets a "Webhooks" section after "Routines", with the topics the spec's "Docs" lists. It includes the three-line browser and API routers for a product that has none, a short signature verification example in Elixir that uses `Signature.verify/5`'s logic inline rather than the module, a data migration example calling `Authorization.grant_to_template_roles("admin", ["webhooks:view", "webhooks:manage"])` for existing accounts, and the removal steps.
- `app/AGENTS.md` gets a short "Webhooks" section in the file's style, with the four rules from the spec.
- Root `AGENTS.md` lists `apps/goodbase_webhooks` among the optional upstream apps, which depends on `goodbase` and `goodbase_web`.
- `apps/goodbase_webhooks/README.md` gets two lines pointing at the `app/README.md` section.

- [ ] **Step 3: Prove the app is removable**

Move `apps/goodbase_webhooks` out of the tree temporarily, comment out the config lines naming it, take `webhooks.rs` out of `commands.rs`, then run `mix compile --warnings-as-errors && mix test` from `app/` and `just cli check`. Expected: PASS. Restore everything. This is not a kept test.

- [ ] **Step 4: Full check**

Run: `mix precommit` and `just cli check` — Expected: PASS (format, credo, doctor, sobelow, dialyzer, tests; Rust fmt, clippy, tests).

- [ ] **Step 5: Verify in the running app**

Use the `verify-goodbase` skill with the opt-in lines on and the routes mounted in a scratch user router, on a disposable database. Run a small receiver on `localhost` that logs each request and verifies the signature.

1. As an admin, create an endpoint for `example:*` from the page. The secret is shown once.
2. Press "Send test event". The receiver logs one request whose signature verifies, and the deliveries log shows it succeeded.
3. Stop the receiver and send again. The log shows a failed attempt and a next attempt about 5 seconds later. Restart the receiver and watch the retry succeed.
4. Make the receiver answer 410. The endpoint is disabled and the admin's bell shows the notification.
5. Re-enable it and redeliver a failed delivery.
6. Repeat create, list deliveries and redeliver through the API with a write key, and check that the secret route returns 403 with a read key.
7. Repeat list deliveries and redeliver through MCP with an OAuth token.
8. Try to save `https://169.254.169.254/` and see the `url` error.

Save screenshots and request logs under `.verify/goodbase/`.
