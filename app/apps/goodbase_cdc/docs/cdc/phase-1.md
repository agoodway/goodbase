# Phase 1 — CDC foundation and configurable outbound webhooks

**Status** — Proposed design against Goodbase `a13519c`. All CDC modules, settings and tables below are proposed. The existing outbound webhook API stays intact.

Capture committed row changes from one PostgreSQL database into the same database through `GoodBase.Repo`. Acknowledge replication only after every selected change has durable work for every configured destination. Deliver asynchronously, at least once. The first destination creates ordinary account webhooks. Product code should continue to emit business events inside the originating transaction when intent matters. A row update cannot distinguish a refund from a correction. Avoid emitting both paths under the same type.

## Ownership and installation

- Add a default-off `goodbase_cdc` umbrella app depending on core and WalEx. Follow [umbrella app selection and migration discovery](https://github.com/agoodway/goodbase/blob/main/app/mix.exs) and [conditional repo config](https://github.com/agoodway/goodbase/blob/main/app/config/config.exs). Keep CDC migrations in its own `priv/repo/migrations`. Include it in optional app selection, release assembly and exclusion tests. Disabled means no replication connection, worker or source DDL. Exclude or delete the app to omit its migrations and dependencies.
- Core and web core know nothing about CDC. Neither optional app depends on the other. Put the source and adapter in `goodbase_webhooks`, accepting plain configuration and string-keyed maps via a runtime callback contract. No CDC struct patterns or compile-time behaviour reference there. CDC owns the struct and invokes configured modules dynamically. A product can also supply its own adapter.
- Configure both ends explicitly in product-owned `app/config/user_app.exs`. Preserve existing webhook sources in the list. No registration by application startup side effect. Validate enabled routes before opening replication, including module availability, exported callbacks, catalog and database prerequisites. An explicitly requested missing adapter is a configuration error. With the bridge omitted, either app works alone. Keep existing outbound permission, navigation and worker setup. Inbound webhooks are unrelated.

## Goodbase user skill

Ship `.agents/skills/gb-cdc/SKILL.md` with phase 1 so an assistant can help downstream users configure, verify and operate CDC in their own Goodbase checkout. Use this frontmatter to allow automatic selection for relevant requests.

```yaml
---
name: gb-cdc
description: Configure and troubleshoot Goodbase change data capture (CDC), account-scoped table routes, outbound CDC webhooks, replication lag and replay.
disable-model-invocation: false
---
```

Start from the installed version, active umbrella apps, product migrations and existing configuration. Adapt examples to the user's schema and preserve unrelated settings. Keep product changes in user-owned files and distinguish database operator steps from application configuration.

- For setup, check publication membership, slot ownership, replica identity and account routing for each operation. Recommend the smallest field allowlist and explain which changes can reach existing wildcard subscribers.
- For destinations, walk through configuring a route and verifying durable handoff. When webhooks are enabled, cover source registration, catalog validation and a local test with two accounts. Support CDC without webhooks and ordinary webhooks without CDC.
- For troubleshooting, trace a change from slot progress through pending work to webhook delivery using sanitized identifiers. Start with read-only checks. Explain replay and gap risks before suggesting recovery. Never automatically drop, advance or recreate a slot.

## Example contract

An operator wants order status changes without buyer details. This example assumes immutable, non-null account ownership enforced in PostgreSQL. The product chooses stable public names independently of physical table names.

```elixir
config :goodbase_webhooks, GoodBase.Webhooks,
  sources: [MyApp.Webhooks.Billing, GoodBase.Webhooks.CDCSource]

config :goodbase_webhooks, GoodBase.Webhooks.CDCSource,
  types: [
    {"orders_inserted", "Order created", %{"id" => 42, "status" => "open"}},
    {"orders_updated", "Order updated", %{"id" => 42, "status" => "paid"}},
    {"orders_deleted", "Order deleted", %{"id" => 42}}
  ]

config :goodbase_cdc, GoodBase.CDC,
  enabled: true,
  stream: "shop_prod_v1",
  publication: "shop_orders",
  slot_name: "shop_prod_cdc",
  destinations: [outbound: GoodBase.Webhooks.CDCDestination],
  tables: %{
    "public.orders" => [
      account_column: "account_id",
      key: ["id"],
      operations: [
        insert: [fields: ["id", "status"], routes: [outbound: [type: "cdc:orders_inserted", fields: ["id", "status"]]]],
        update: [fields: ["id", "status"], routes: [outbound: [type: "cdc:orders_updated", fields: ["id", "status"]]]],
        delete: [fields: ["id"], routes: [outbound: [type: "cdc:orders_deleted", fields: ["id"]]]]
      ]
    ]
  }
```

Supply replication credentials through runtime secrets. With webhooks absent, remove the two webhook settings and substitute e.g. `destinations: [audit: MyApp.Audit]` and `routes: [audit: [name: "orders", fields: ["id"]]]` for each desired operation. Reject empty routes, repeated destination IDs per operation, unknown fields, ambiguous table names and invalid operation names. One destination ID denotes one independently retried subscription.

### Publication and replica identity

Provision explicitly through product migrations and operator setup. Never publish all tables. The example uses a unique index eligible for [replica identity](https://www.postgresql.org/docs/current/logical-replication-publication.html) with both columns declared NOT NULL.

```sql
CREATE UNIQUE INDEX orders_cdc_identity ON public.orders (account_id, id);
ALTER TABLE public.orders REPLICA IDENTITY USING INDEX orders_cdc_identity;
CREATE PUBLICATION shop_orders FOR TABLE public.orders
  WITH (publish = 'insert, update, delete');
SELECT * FROM pg_create_logical_replication_slot('shop_prod_cdc', 'pgoutput');
```

Create the slot once after publication setup and record its consistent point. Capture starts there, with no historical snapshot. Require logical WAL, available senders and slots, a direct TLS replication connection and a dedicated replication login. Keep DDL authority separate. Validate actual publication membership, operation flags, database, slot plugin, columns, types and identity against the manifest before streaming and after schema changes. Use plain tables initially. Reject partitions, row filters, unexpected tables and TRUNCATE publication. Exclude CDC, webhook, job and other infrastructure tables to avoid feedback. Publication flags apply across tables. Validate identity for every published update/delete even if a local rule ignores that operation. Use separate publications if necessary.

| Operation | Route and project from | Requirement |
| --- | --- | --- |
| Insert | New tuple | Account and declared key present |
| Update | New tuple | Apply the table ownership policy before routing |
| Delete | Old identity or full old tuple | Account, key and every selected field available there |

DEFAULT with an ID-only primary key cannot route deletes by account. Prefer a suitable identity index for narrow deletes. FULL permits more old fields at higher WAL and data exposure cost. NOTHING is unsuitable for published updates/deletes. Never treat non-key placeholders in a key tuple as actual null values. For updates without an old image, require a database constraint mechanism such as a trigger preventing account reassignment, or require FULL and compare both images. Do not infer past ownership by querying today's row. Tables requiring joins need an explicit product outbox.

Default each table to `ownership: :immutable` and reject transfers. For `ownership: :transferable`, validate before startup that the source supplies trusted old and new account IDs for updates and the old ID for deletes. Require FULL unless equivalent source guarantees are verified. Missing required ownership fails capture before acknowledgement.

Same-account updates follow normal routes. On a transfer, atomically persist one metadata-only invalidation per affected account and configured realtime resource. Neither hint identifies the other account. Skip all ordinary update routes for that change, including webhooks and triggers. Products requiring transfer actions must model them explicitly.

### Shared change and destination boundary

`GoodBase.CDC.Change` v1 carries `stream` (stable source generation), `lsn` (commit LSN, canonical PostgreSQL hex text), `change_index` (original zero-based transaction ordinal), `occurred_at` (UTC commit DateTime), `table` (schema qualified), `operation` (insert/update/delete), `account_id` (validated Goodbase account ID) and `fields` (only the destination’s projected values). Serialize with string keys, ISO 8601 UTC time, string operation and explicit version. Preserve JSON null. Define codecs per supported type, including lossless decimal strings. Reject unsupported types, unavailable unchanged TOAST values in required fields and malformed identities. Never substitute the current row. No raw tuples, diffs, routing-only columns or secrets in stored payloads, samples or diagnostics. Allowlisting a JSON column exposes its entire contents. Prefer scalar columns.

Phase 1 owns normalization, persistent retries and the callback contract. A destination validates its route at startup and receives `deliver(change_map, route)` in a short Repo transaction. Return `:ok` after durable local acceptance, `{:error, reason}` for retry or `{:reject, code}` for operator review. Pass the original identity through every retry. No remote I/O inside the transaction.

- Phase 2 can enqueue PgFlow/Jido work using its own adapter and idempotency key. It owns workflow semantics. Existing webhook delivery already uses PgFlow.
- Phase 3 can persist a broadcast intent and own channel authorization, reconnect and client dedupe. The account ID is routing data, never proof of subscriber access. A socket send alone cannot prove durable acceptance.
- Both phases share the change identity without new slots or dependencies in phase 1. Additional fields require explicit review for every destination. No global delivery order, atomic visibility across destinations or exactly-once external effects.

## Destination fields

Each table operation declares a shared field allowlist. Every route must explicitly select a subset. Reject missing lists, wildcards, unknown columns and selections outside the allowlist before opening replication. Schema additions never expand a selection. Use `fields: []` for metadata alone. Account and ordering keys used internally do not implicitly enter the payload.

Persist shared change metadata once and store each immutable projection on its destination work item. Never hand the combined field set to an adapter. Test disjoint selections, omitted lists, new columns and metadata-only delivery on capture and replay.

## Destination ordering

Default to `ordering: :none`. A destination can opt into `ordering: {:key, [:id]}` for record order or use stable fields such as `[:conversation_id]`. Validate that every routed operation supplies non-null, immutable key fields, including deletes. Persist the resolved key at capture. Scope it by stream, destination and account. Drain before changing the key definition.

Dispatch only the earliest unresolved item per key by numeric commit LSN and original change index. A locked, delayed or quarantined predecessor blocks that key until success or explicit audited resolution. Apply this eligibility check before skipping locked rows. Other keys proceed independently. Ordering ends at durable adapter acceptance. HTTP delivery and asynchronous workflow completion require separate downstream guarantees.

## Reader and durable handoff

Target [WalEx 4.10.0](https://github.com/agoodway/walex/tree/v4.10.0). Its [delivery guide](https://github.com/agoodway/walex/blob/v4.10.0/docs/guides/delivery-guarantees.md) requires PostgreSQL 13+, default middleware, a durable slot and an event module for processing-aware acknowledgement. Set `slot_policy: :existing_only`, `durable_slot: true`, `ack_after_processing: true`, explicit publication and slot, `subscriptions: [:all_tables]` within that restricted publication and exactly one synchronous `process_all/1` transaction module. Never use receipt acknowledgement or spawn work and return.

One designated reader deployment owns the environment-specific slot. Replicas may run dispatchers. During takeover fence the old reader, verify the active PID and wait for release. PostgreSQL allows only one active consumer per slot. Never generate per-node slot names or terminate an unknown consumer. Keep a durable stream registration with cluster identity, database, slot, publication fingerprint, generation and initial point. Validate every reconnect. The [WalEx server](https://github.com/agoodway/walex/blob/v4.10.0/lib/walex/replication/server.ex) waits for a missing slot on cold start and reconnect under `:existing_only`. The default policy can create one, so set the policy explicitly. A preflight query alone races with slot loss. Restrict slot administration and audit recreation under the same name.

1. On COMMIT, sort [WalEx changes](https://github.com/agoodway/walex/blob/v4.10.0/lib/walex/changes.ex) by supplied index because the list is newest first. Never renumber after filtering. Validate metadata and project only configured operations. Count deliberate exclusions. Unknown relations or unsafe routing fail the whole transaction.
2. In one synchronous durable Repo transaction insert a receipt keyed by `(stream, lsn)`, then immutable changes keyed by `(stream, lsn, change_index)` and pending work keyed by that triple plus destination ID, scoped account ID and, for realtime, resource. Store route, payload version and configuration revision. When triggers are enabled, support a dedicated activation marker in the publication for phase 2 consent boundaries. Process it in commit order as internal metadata only, never as a routable change. For trigger routes, evaluate bounded declarative predicates and eligibility in this same transaction. Persist the decision, including zero matches, and matching intents before acknowledgement. Use available allowlisted old values transiently for transitions. Exclude arbitrary callbacks, unbounded queries and remote calls. Workers recheck authorization without rematching rules. Use database unique constraints. A committed receipt proves the entire batch, including an intentionally empty batch, already landed. Concurrent conflicts wait for commit and skip the whole batch. Check source identity and transaction shape on replay, halt on inconsistent reuse. Never add a newly configured route to a replayed batch.
3. Return normally only after commit or verified duplicate. **Raise on any failure**, including returned error tuples and uncertain commit outcomes. WalEx ignores handler return values. It can report the handled commit end position or advance over idle WAL between transactions. The change's commit LSN identifies data and is never a manual acknowledgement cursor.
4. Dispatchers poll due work using row locks with `SKIP LOCKED` and an index on state and next attempt. In one transaction lock a pending row, call its adapter and mark complete. Roll back on failure. Record bounded exponential retry with jitter or a terminal rejection in a separate conditional update if still pending. A crash releases locks. Retain exhausted work for audited requeue under its original identity. Missing destination modules pause affected work.
5. Purge projected payloads after all routes finish and the retention window expires. Keep compact receipt tombstones for the stream lifetime, including through slot rewinds. This costs storage but prevents late replay from resurrecting deliveries. Drain pending work before removing routes. Fence readers and drain through a known boundary before changing publication membership or projections. Use a new generation for discontinuities, never routine restarts.

This adds a database write and polling delay but keeps downstream outages off the replication connection. Large transactions still occupy WalEx memory and block later commits. Bound source batch sizes, test processing time against sender timeouts and stop on oversized transactions without partial acknowledgement.

## Webhook handoff

Implement [Source](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase_webhooks/lib/goodbase/webhooks/source.ex) with key `"cdc"`, display name and one EventType per configured suffix. Supply stable name, label, description and a synthetic string-keyed JSON sample matching the actual data shape. Generate samples with the same envelope builder. Read config without a running reader. Run [Catalog.validate!](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase_webhooks/lib/goodbase/webhooks/catalog.ex) and fetch every mapped type. Reserve the source key, respect the lowercase identifier limits and reject duplicates. Keep names additive. Review every addition because existing `cdc:*` endpoints automatically receive new types.

For the example update, build data like this, keeping account and replication metadata internal.

```json
{"table":"public.orders","operation":"update","fields":{"id":42,"status":"paid"}}
```

Verify the account still exists and use [GoodBase.Webhooks.emit/4](https://github.com/agoodway/goodbase/blob/main/app/apps/goodbase_webhooks/lib/goodbase/webhooks.ex) in the dispatcher's transaction and process.

```elixir
GoodBase.Webhooks.emit(account_id, type, data, occurred_at: commit_datetime)
```

The context checks enabled exact or wildcard subscriptions for that account **at dispatch time**. It owns the envelope, event UUID, account slug, deliveries and PgFlow enqueue. No direct webhook writes. On `{:ok, event}` record its ID with completion. On `{:ok, nil}` complete as no subscribers. Later subscriptions receive no backfill. A missing account is a rejection, never a fallback account. Roll back on errors, exceptions or job enqueue failure. Quarantine permanent errors such as exceeding the 256 KiB encoded envelope limit. Verify nested Repo rollback and PgFlow atomicity before release. A crash after commit leaves the work complete. HTTP retries can still duplicate requests, so receivers dedupe by webhook event ID.

## Operations and recovery

Default to bounded WAL retention to protect database availability. Operators set and verify a finite PostgreSQL retention budget for the deployment. Goodbase reports the effective policy and alerts on mismatches. It never changes cluster settings automatically. Slot invalidation triggers the gap recovery procedure below. Never silently recreate a slot or advance past missing work.

Operators may explicitly opt into unbounded slot retention to prioritize preserving events. This can exhaust disk and interrupt writes. Require free-space monitoring, projected exhaustion alerts and an intervention plan. Use remaining disk headroom for alerts when there is no finite slot budget. Neither policy guarantees recovery from every failure.

Monitor slot activity, `wal_status`, bytes from current WAL to `confirmed_flush_lsn` and to `restart_lsn`, free disk, reader failures and last successful handoff. Track oldest pending age, counts, retries and rejections per destination separately from webhook delivery failures. Quiet tables can have old commit times. Alert on unexpected inactivity, sustained backlog growth, repeated failing positions or projected disk exhaustion before operator response. Set a WAL retention budget from peak WAL rate and tolerated outage. A cap protects the primary at the cost of possible slot invalidation. Use bounded metric labels and sanitized errors.

| Failure | Response |
| --- | --- |
| Reader or Repo unavailable | Restore connectivity, resume the same slot and verify lag falls. Replays hit receipts. |
| Bad tuple, routing violation or schema drift | Stop progress, alert with stream and position, repair decoder/config and replay. Never skip silently. |
| Destination outage | Continue capture while storage permits. Repair, requeue and monitor backlog. Pause source writes if storage is threatened. |
| Slot missing, lost, externally advanced or failover continuity uncertain | Fence readers and writes. Preserve pending work. Verify source lineage, retained WAL and receipt consistency. Resume only with proven continuity. Otherwise record the gap, reconcile against an authoritative audit log or snapshot and establish a new slot and generation before resuming writes. A snapshot cannot reconstruct deletes or intermediate events. Report unrecoverable loss explicitly. |
| Planned disable or removal | Quiesce writes, drain capture and deliveries, stop reader, verify ownership and explicitly retire the slot and publication if dedicated. Disabling the app alone retains WAL. |

## Destination recovery

When continuity cannot be proven, persist the gap and track recovery independently for each affected destination. Each adapter declares a recovery strategy. Default to manual review for webhooks and agent triggers. Realtime can invalidate affected resources once reads are consistent. Product adapters may rebuild derived state from an authoritative snapshot or reconcile against a product-provided event archive. A rebuild restores current state only. Never infer historical external actions from a snapshot.

Record the source generation, known gap boundaries, affected routes and per-route outcomes. Make recovery resumable by gap and destination. Preserve pending deliveries separately. Require explicit operator resolution of unrecoverable loss before closing the gap.

### Recovery permissions and audit

Products assign `cdc:view`, `cdc:replay` and `cdc:manage` to roles. Default to installation administrators only. Account grants permit inspection and replay of that account’s failed work only. Enforce scope server-side on every operation. Existing webhook permissions grant no CDC access. Reserve stream administration, gap resolution and terminal discard for installation administrators with `cdc:manage`. Account roles cannot override this boundary.

Require explicit confirmation for destructive operations. Audit every replay, recovery and discard with actor, reason, timestamp, affected identifiers and outcome. Exclude payloads and credentials.

## Verification and acceptance

- Verify account grants cannot inspect or replay another account’s work or authorize infrastructure operations. Verify confirmation and audit records for destructive actions.

Use real logical PostgreSQL with isolated slot names and cleanup, plus unit tests for projection and adapter validation. Run the umbrella checks and release boot matrix with CDC and webhooks independently included, excluded and disabled. Release requires all of the following.

- A rolled-back write produces nothing. Two updates to one row in a mixed-table transaction retain distinct original indices. Inject failure during handoff and observe no partial rows or acknowledgement past the failed commit, including requested keepalives. Kill after commit before feedback and prove one work item per route on replay.
- Exercise DEFAULT, USING INDEX and FULL with deletes, missing old images, unchanged TOAST, nulls, ownership changes, sensitive columns and identical table names in different schemas. No cross-account or unlisted data reaches storage, logs or endpoints.
- Test exact, wildcard, disabled and foreign-account endpoints, no listeners, catalog collisions, removed accounts and oversized bodies. Fail after emit before completion and verify event, deliveries and job all roll back. Race two workers and replay after completion. Observe one event and one delivery per matching endpoint.
- Race two dispatchers on a key with multiple changes in one transaction. Verify a locked, retrying or quarantined head cannot be overtaken, another key progresses and resolution releases the next change in order.
- Hold a destination offline while another progresses. Restart readers, contend for the slot, invalidate it and cold-start without it. Verify alarms, no implicit recreation, recovery instructions and retention behavior. Benchmark peak transaction size and catch-up throughput against the deployment's WAL budget.

- Simulate slot loss with manual and automatic destinations. Restart during recovery and verify completed work stays complete, unresolved gaps remain visible and no external actions are synthesized.
- Verify the shipped `gb-cdc` frontmatter includes boolean `disable-model-invocation: false`. Test discovery with an unnamed request such as “Send CDC order deletes to account webhooks in Goodbase.” Confirm the skill catches an ID-only replica identity, preserves existing sources and explains how to verify account isolation. Exercise a lag diagnosis with webhooks excluded and a missing slot without destructive recovery.

## WalEx dependency decision

Pin `{:walex, "== 4.10.0"}` in the optional CDC app when implemented. The [Hex release](https://hex.pm/packages/walex/4.10.0) includes both required safeguards. Verify them again through the Goodbase reader before rollout and on dependency upgrades.

1. With `slot_policy: :existing_only`, require a compatible permanent slot on startup and reconnect. Never create a replacement. Test a missing slot after preflight and reject temporary, incompatible or lost slots.
2. Keep raw row data out of internal replication errors and OTP crash reports. Decode and dispatch failures must disconnect with backoff without advancing acknowledgement past failed work. Inject a sentinel value, exercise both failure paths, inspect logs and telemetry, and prove replay on reconnect.

Goodbase owns explicit slot and publication provisioning, startup validation, application error sanitization, alerting and recovery. Measure replication health from PostgreSQL and local handoff and dispatch records. Do not depend on new WalEx telemetry events. Keep application failures visible to WalEx by raising a safe exception after rollback.

## Configurable operating defaults

Use these initial settings until deployment benchmarks establish better values. Validate peak transaction memory, sustained catch-up throughput and time to respond before rollout.

- Warn above 10,000 changes or 10 MiB of projected data per source transaction. These are monitoring thresholds only. They do not limit decoder memory. Batch bulk writes at the source.
- Retry transient capture failures with backoff and alerts without acknowledging the failed commit. Halt on unsafe routing or loss of continuity. For destination handoff, allow 10 total attempts with exponential backoff and jitter starting at 5 seconds and capped at 15 minutes. Quarantine permanent failures immediately and exhausted work after the last attempt. Keep webhook HTTP retries and phase 2 execution retries independent.
- Purge completed CDC payloads 24 hours after all routes settle. Retain pending work until resolution. Require review of unresolved quarantined work at 30 days without automatic deletion. Retain compact receipts for the stream lifetime and operational metrics for 30 days.
- Warn on active capture backlog age at 30 seconds and escalate at 5 minutes. For unexpected reader inactivity use 30 seconds and 2 minutes. For oldest pending destination work use 1 and 15 minutes. Measure reader health independently of table activity. For bounded WAL retention warn at 50% of the configured budget and escalate at 80%. Alert earlier if projected disk exhaustion precedes operator response.
