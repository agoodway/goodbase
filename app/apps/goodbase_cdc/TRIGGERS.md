# CDC workflows

This destination is optional and off by default. Start with local PgFlow jobs and flows delegated to current members. Service execution, product actions, spending, MCP summaries and realtime subscriptions each require separate configuration. No provider credentials or Jido runtime are bundled. Treat product worker code as trusted. CDC cannot sandbox Elixir or detect undeclared SQL or external effects.

## Configure the publication and application

Follow the [reader setup](README.md) first. For this destination only, include the append-only table public.cdc_trigger_markers in the same publication as the product tables. Restrict marker writes to the application. Its composite primary key supplies identity. Never expose markers to other destinations or use them as a rule source. Fence and drain before changing publication membership and follow the source generation procedure. Migrate before enabling.

For example, use the following entries in user_app.exs alongside the existing reader and worker settings. Register the permission feature only once. The example assumes a product permission named tickets:view.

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

Use the marker declaration exactly as shown. Merge product tables and route projections explicitly because a second tables map replaces the first. Use immutable field names, scalar values and string input keys. Each selected field, including a predicate, must appear in the trigger route for every operation. Equality uses the after image. A transition such as `transition: {"status", "open", "pending"}` requires UPDATE with FULL identity. DELETE supports before selectors only. Missing data records a per-rule failure. Explicit null is available and must be handled by the worker. Account transfers never start work. Declare all writes including indirect effects. Cycles are rejected across the configured rules.

Observation records decisions without projected input. Switch to `mode: :live` for new matches. Set `paused: true` to stop admission and scans while continuing capture, reconciliation and existing runs. Keep definitions and workers installed through drain. A changed rule, worker BEAM digest, schema or PgFlow definition needs a new version and fresh grant. Bump versions for changes in downstream product logic too. Configuration is deployment-owned. Do not hot-swap rules on a running reader.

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

Use `{:flow, Module}` and register under flows for a flow. Every step must delegate to Dispatch.step/2 with its real PgFlow context. Use single, unconditional steps, no start delay, at most 16 steps, 3 attempts and 60 seconds per step. Use a 30-second retry base. Keep the total within 24 hours. No map steps. Reserve a unique queue per worker. Declare all input keys as :integer, :string or :boolean. The 8192-byte limit applies to encoded JSON. Scope every lookup by account and check resource permissions in cdc_authorized?/2. Repeat resource, revision and write checks inside cdc_perform/4. Return :ok after a local write, :stale or :denied without writes, or raise to roll back and retry. No network I/O. Only the opaque execution ID enters PgFlow. The step receipt and local write share the Repo transaction.

## Consent and recovery

Call GoodBase.CDC.Triggers.grant(scope, "index", {:membership, account_user_id}) after registration. The caller needs cdc:manage and the target permission. The delegate needs that permission in the same active account. The returned UUID is a generation. Only commits strictly after capture of its activation marker qualify, including when the reader was behind. Use revoke(scope, grant_id) before granting again. A recorded gap invalidates old generations even once closed. Never reuse a stream name after losing continuity.

The immutable transaction receipt fences replay across redeployments. cdc_trigger_decisions references it directly so ordinary destination retention cannot remove ownership. Inspect result codes for denied, unavailable, invalid, fanout and overflow. Only admitted matches retain projected inputs. Settled inputs expire 24 hours after source commit. Retain receipt and effect tombstones through the stream lifetime.

Defaults under limits are active 24, active_per_account 4, active_per_rule 8, matches_per_change 4, backlog 1000 per account and starts_per_minute 100 per rule. A transaction advisory lock serializes admission counts across nodes. Running and investigation rows hold capacity and serialization keys. Serialization prevents overlap only. Dispatch failures retry eight times including the initial attempt with jittered exponential delay. PgFlow owns step retries. Missing runs and ambiguous success retain slots for operator investigation. Never enqueue replacements based on age. Check PgFlow registration and the shared GoodBase.Repo before enabling. Separate Repos or absent registrations disable admission while capture continues.

GoodBase.CDC.Triggers.Access.failures(scope) requires cdc:view. Use replay(scope, intent_id) with cdc:replay and current resource authority for dead work under 24 hours. Replays preserve receipts. Installation superadmins can call resume(scope, "index") after resolving a loop. Monitor the trigger_decision, trigger_paused, trigger_blocked, trigger_failure and trigger_settled events under [:goodbase, :cdc]. Also monitor queue age and held slots directly.

```sql
SELECT rule, state, count(*), min(occurred_at), sum(failures)
FROM cdc_trigger_intents GROUP BY rule, state;
SELECT rule FROM cdc_trigger_breakers WHERE paused;
```

Rules are private by default. A product adapter can call Access.list_summaries(scope, limit: 50) and Access.fetch_summary(scope, execution_id) for visibility :owner or :account. The execution UUID and only the declared expose fields from [:status, :attempt, :rule] are returned. Current routines:view, target and resource checks apply before the limit. Changed definitions and expired inputs hide results. An empty exposure list hides the run. Owner visibility requires the original user and membership. Service accounts have no human owner. See [Routines and the opt-in MCP tools](docs/cdc/routine-summaries.md) for the provider and server registrations. OAuth realtime uses an independent [resource policy](../goodbase_realtime/README.md).

## Service execution

Migrate core and CDC together. See [service configuration and rollback](docs/cdc/service-workflows.md). Register the resolver in the existing ServiceAccounts settings, allow only reviewed permissions and explicitly list eligible target modules. Use account-wide targets whose resource checks can operate without a user. For example, for an indexer using the catalogued permission `files:view`, merge these settings with the application's existing lists.

```elixir
config :goodbase, GoodBase.ServiceAccounts,
  safe_permissions: ["files:view"],
  resolvers: [cdc: GoodBase.CDC.Triggers.Service]

config :goodbase_cdc, GoodBase.CDC.Triggers.Service, [Desk.IndexFile]
```

Grant the permission to a live service account in the same tenant. The human grantor also needs service account delegation and inspection access. Pass `{:service_account, service.id, service.generation}` to `Triggers.grant/3`. Use private or account visibility. Grantor departure leaves this identity intact. Suspension, revocation or a changed generation fences later work. Revoke the old grant and grant the new generation explicitly. Never infer a user from the grantor. The requester of a backfill still needs current access.

## Product actions and spending

Register `GoodBase.CDC.Triggers.ActionJob` alongside your existing PgFlow jobs as shown in the [action guide](docs/cdc/actions.md). Set `action_adapter` under `GoodBase.CDC.Triggers` to a product implementation of [ActionAdapter](lib/goodbase/cdc/triggers/action_adapter.ex). Select `target: {:action, Desk.ClassifyTicket}`. The target supplies `cdc_schema/0` and `cdc_authorized?/2`. The adapter validates declared writes and schema at startup. Run synchronous local effects inside the step transaction with adapter retries disabled. Detached agents and revision backfill are unsupported for actions.

Leave out `spending` for an unpaid action. For paid work set it to a registered operation name and implement the adapter's local request builder. Configure [shared spending](../../../docs/spending.md) separately. Pin the operation's `authority` to `GoodBase.CDC.Triggers.ActionJob`, its rule to the rule name string and its permission to the target permission. Limit lifetime calls to one and provide finite prices, quantities, timeout and all daily policies, including the executor principal. The provider call runs outside the step transaction. Authorization runs again before the local effect. Use the effect key for idempotency and recover confirmed results by call ID on a retry.

Inspect `budget_exhausted` separately from uncertain delivery. An `investigate` intent holds capacity. Verify provider evidence and reconcile the spending receipt before resolving workflow effects. Ledger settlement alone does not resume the workflow. Never resend an ambiguous call. Test the [combined path](docs/cdc/wave3-integration.md) before enabling.

## Current-record backfill

Opt in with `revision_key: ["id", "revision"]` on an insert-capable rule and implement cdc_batch(scope, cursor, limit). Return {records, next_cursor} with account-scoped, authorized current after images, string field names and at most limit records. Use stable keyset pagination and a non-secret cursor up to 256 bytes. Nil starts and ends the scan. Keep batches short and local. Include record identity and an immutable revision in the key. Equal account, rule, key values and step share one effect across scans, grants and live work.

Call GoodBase.CDC.Triggers.Backfill.start(scope, "index") separately. Use progress(scope, scan_id) and cancel(scope, scan_id). Done means enumeration finished. Cancellation still stops pending effects. The poller checks the requester and delegate again, reads at most 50 records per batch and expires authorization after 24 hours. Product queries must enforce tenant and resource predicates. A failing batch rolls back and needs investigation if it keeps failing.
