# CDC workflows

The triggers destination is optional and off by default. Start with local PgFlow jobs and flows delegated to current account members. Service execution, product actions, spending, MCP summaries, and realtime subscriptions each require separate configuration. Goodbase bundles no provider credentials and no Jido runtime. Treat product worker code as trusted because CDC cannot sandbox Elixir or detect undeclared SQL or external effects.

## Configure the publication and application

Follow the [reader setup](README.md) first. For this destination only, include the append-only table `public.cdc_trigger_markers` in the same publication as your product tables. Restrict marker writes to the application. Its composite primary key supplies replica identity. Never expose markers to other destinations or use them as a rule source. Fence and drain before changing publication membership and follow the source generation procedure. Run migrations before enabling triggers.

Add the following entries to `app/config/user_app.exs` alongside your existing reader and worker settings. Register the permission feature only once. The example assumes a product permission named `tickets:view`.

```elixir
config :goodbase, :extra_permission_features, cdc: GoodBase.CDC.Permissions
config :goodbase, GoodBase.PgFlow, jobs: [Desk.IndexTicket]
config :goodbase_cdc, :extra_destinations, triggers: GoodBase.CDC.Triggers

config :goodbase_cdc, GoodBase.CDC,
  tables: %{
    "public.cdc_trigger_markers" => [
      account_column: "account_id", key: ["id"],
      operations: [insert: [fields: ["id"], routes: [triggers: [fields: ["id"]]]]]
    ],
    "public.tickets" => [
      account_column: "account_id", key: ["id"],
      operations: [
        insert: [fields: ["id", "revision"], routes: [triggers: [fields: ["id", "revision"]]]]
      ]
    ]
  }

config :goodbase_cdc, GoodBase.CDC.Triggers,
  enabled: true,
  mode: :observe,
  rules: [
    index: [
      version: 1, table: "public.tickets", operations: [:insert],
      target: {:job, Desk.IndexTicket}, permission: "tickets:view",
      input: %{"id" => {:after, "id"}, "revision" => {:after, "revision"}},
      serialize_by: "id", writes: ["public.ticket_index"]
    ]
  ]
```

Use the marker declaration exactly as shown. Merge product tables and route projections explicitly because a second `tables` map replaces the first. Use immutable field names, scalar values, and string input keys. Every selected field, including any predicate field, must appear in the trigger route for every operation. Equality predicates check the after image. A transition such as `transition: {"status", "open", "pending"}` requires `UPDATE` with `FULL` replica identity. `DELETE` supports `:before` selectors only. Missing data records a per-rule failure. Explicit null values pass through to the worker, which must handle them. Account transfers never start work. Declare all writes including indirect effects. Startup validation rejects write cycles across configured rules.

Observation mode records decisions without storing projected input. Switch to `mode: :live` to admit new matches. Set `paused: true` to stop admission and backfill scans while continuing capture, reconciliation, and active runs. Keep rule definitions and workers installed while draining. Any change to a rule, worker BEAM digest, schema, or PgFlow definition requires a new version and a fresh grant. Bump versions for changes in downstream product logic too. Configuration belongs to the deployment, so do not hot-swap rules on a running reader.

## Worker contract

```elixir
defmodule Desk.IndexTicket do
  use PgFlow.Job
  @job queue: :desk_index_ticket, max_attempts: 3, base_delay: 30, timeout: 60

  perform do
    fn _, ctx -> GoodBase.CDC.Triggers.Dispatch.step(__MODULE__, ctx) end
  end

  def cdc_schema, do: %{"id" => :integer, "revision" => :integer}
  def cdc_authorized?(scope, input), do: Desk.Tickets.visible?(scope, input["id"])

  def cdc_perform(_step, scope, input, effect_key) do
    Desk.Tickets.index_if_current(scope, input["id"], input["revision"], effect_key)
  end
end
```

Use `{:flow, Module}` and register the module under `flows` for a multi-step flow. Every step must delegate to `GoodBase.CDC.Triggers.Dispatch.step/2` with its real PgFlow context. Use single, unconditional steps with no start delay, at most 16 steps, 1 to 3 attempts, and 1 to 60 seconds per step. Use a 30-second retry base and keep total run time within 24 hours. Do not use map steps. Reserve a unique queue for each worker. Declare every input key as `:integer`, `:string`, or `:boolean`. Encoded JSON inputs must stay within 8,192 bytes. Scope every lookup by account and check resource permissions in `cdc_authorized?/2`. Repeat resource, revision, and write checks inside `cdc_perform/4`. Return `:ok` after a local write, return `:stale` or `:denied` without writing, or raise to roll back and retry. Workers must not perform network I/O. Only the opaque execution ID enters PgFlow. The step receipt and local write share the `GoodBase.Repo` transaction.

## Consent and recovery

Call `GoodBase.CDC.Triggers.grant(scope, "index", {:membership, account_user_id})` after registration. The caller needs `cdc:manage` and the target permission. The delegate needs that permission in the same active account. The call returns `{:ok, grant_id}` for the new grant generation. Only commits strictly after capture of its activation marker qualify, even when the reader was behind. Call `GoodBase.CDC.Triggers.revoke(scope, grant_id)` before creating a new grant. A recorded gap invalidates earlier generations even after the gap closes. Never reuse a stream name after losing continuity.

The immutable transaction receipt fences replay across redeployments. `cdc_trigger_decisions` references it directly so ordinary destination retention cannot remove ownership. Inspect result codes for `denied`, `unavailable`, `invalid`, `fanout`, and `overflow`. Only admitted matches retain projected inputs. Settled inputs expire 24 hours after the source commit. Retain receipt and effect tombstones for the lifetime of the stream.

Default values under `:limits` are `active: 24`, `active_per_account: 4`, `active_per_rule: 8`, `matches_per_change: 4`, `backlog: 1000` per account, and `starts_per_minute: 100` per rule. A transaction advisory lock serializes admission counts across nodes. Running and investigation rows hold capacity and serialization keys. Serialization prevents overlap only. Dispatch failures retry up to eight total attempts with jittered exponential delay. PgFlow owns step retries. Missing runs and ambiguous outcomes hold their slots for operator investigation. Never enqueue replacements based on age. Verify PgFlow registration and the shared `GoodBase.Repo` before enabling triggers. Separate repos or missing registrations disable admission while capture continues.

`GoodBase.CDC.Triggers.Access.failures(scope)` requires `cdc:view`. Call `GoodBase.CDC.Triggers.Access.replay(scope, intent_id)` with `cdc:replay` and current resource authority to requeue dead work under 24 hours old. Replays preserve existing receipts. Installation superadmins can call `GoodBase.CDC.Triggers.Access.resume(scope, "index")` after resolving a loop. Monitor the `trigger_decision`, `trigger_paused`, `trigger_blocked`, `trigger_failure`, and `trigger_settled` events under `[:goodbase, :cdc]`. Monitor queue age and held slots directly as well:

```sql
SELECT rule, state, count(*), min(occurred_at), sum(failures)
FROM cdc_trigger_intents GROUP BY rule, state;
SELECT rule FROM cdc_trigger_breakers WHERE paused;
```

Rules are private by default. A product adapter can call `GoodBase.CDC.Triggers.Access.list_summaries(scope, limit: 50)` and `GoodBase.CDC.Triggers.Access.fetch_summary(scope, execution_id)` when a rule declares `visibility: :owner` or `visibility: :account`. Those functions return the execution UUID and only the declared `expose` fields from `[:status, :attempt, :rule]`. Current `routines:view`, target, and resource checks run before the limit applies. Changed definitions and expired inputs hide results. An empty `expose` list hides the run. Owner visibility requires the original user and membership. Service accounts have no human owner. See [Routines and the opt-in MCP tools](routine-summaries.md) for the provider and server registrations. OAuth realtime uses an independent [resource policy](../realtime.md).

## Service execution

Migrate core and CDC together. See [service configuration and rollback](service-workflows.md). Register the resolver in your existing `GoodBase.ServiceAccounts` settings, allow only reviewed permissions, and list eligible target modules explicitly. Use account-wide targets whose resource checks operate without a user. For an indexer that uses the catalogued permission `files:view`, merge these settings with your application's existing lists:

```elixir
config :goodbase, GoodBase.ServiceAccounts,
  safe_permissions: ["files:view"],
  resolvers: [cdc: GoodBase.CDC.Triggers.Service]

config :goodbase_cdc, GoodBase.CDC.Triggers.Service, [Desk.IndexFile]
```

Grant the permission to a live service account in the same tenant. The human grantor also needs `service_accounts:delegate` and `service_accounts:view`. Pass `{:service_account, service.id, service.generation}` to `GoodBase.CDC.Triggers.grant/3`. Use `:private` or `:account` visibility. If the grantor leaves, the service identity stays active. Suspension, revocation, or a changed generation fences later work. Revoke the old grant and grant the new generation explicitly. Never infer a human user from the grantor. A backfill requester still needs current access.

## Product actions and spending

`GoodBase.CDC.Plugin` supplies `GoodBase.CDC.Triggers.ActionJob` through its `:pgflow_group` registration, so select `goodbase:pgflow` on worker nodes as shown in the [action guide](actions.md). Set `action_adapter` under `GoodBase.CDC.Triggers` to a product module that implements [ActionAdapter](../../../app/apps/goodbase_cdc/lib/goodbase/cdc/triggers/action_adapter.ex). Set `target: {:action, Desk.ClassifyTicket}`. The target supplies `cdc_schema/0` and `cdc_authorized?/2`. The adapter validates declared writes and the schema at startup. Run synchronous local effects inside the step transaction with adapter retries disabled. Detached agents and revision backfills are unsupported for actions.

Omit `spending` for an unpaid action. For paid work, set `spending` to a registered operation name and implement the adapter's local `request/3` builder. Configure [shared spending](../spending.md) separately. Pin the operation's `authority` to `GoodBase.CDC.Triggers.ActionJob`, its `rule` to the rule name string, and its `permission` to the target permission. Limit lifetime calls to one and configure finite prices, quantities, timeout, and all daily policies including the executor principal. The provider call runs outside the step transaction, and authorization runs again before the local effect. Use the effect key for idempotency and recover confirmed results by call ID on a retry.

Inspect `budget_exhausted` separately from uncertain delivery. An `investigate` intent holds capacity. Verify provider evidence and reconcile the spending receipt before resolving workflow effects. Ledger settlement alone does not resume the workflow. Never resend an ambiguous call. Test the [combined path](integration-testing.md) before enabling paid actions.

## Current-record backfill

Opt in with `revision_key: ["id", "revision"]` on an insert-capable rule and implement `cdc_batch(scope, cursor, limit)`. Return `{records, next_cursor}` with account-scoped, authorized current after images, string field names, and at most `limit` records. Use stable keyset pagination and a non-secret cursor of at most 256 bytes. Pass `nil` to start and return `nil` to end the scan. Keep batches short and local. Include record identity and an immutable revision in the key. Equal account, rule, key values, and step share one effect across scans, grants, and live work.

Start a scan with `GoodBase.CDC.Triggers.Backfill.start(scope, "index")`, check progress with `progress(scope, scan_id)`, and stop it with `cancel(scope, scan_id)`. A `done` state means enumeration finished. Cancellation still stops pending effects. The poller checks the requester and delegate again on each batch, reads at most 50 records per batch, and expires scan authorization after 24 hours. Product queries must enforce tenant and resource predicates. A failing batch rolls back and requires operator investigation if it keeps failing.
