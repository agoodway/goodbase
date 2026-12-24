# GoodBase CDC (`goodbase_cdc`)

PostgreSQL logical replication change data capture, account-scoped routing, and authorized PgFlow triggers for Goodbase.

## Installation

CDC ships in Goodbase. If you previously installed the standalone package, remove its Git dependency and preserve the existing migration history and stream configuration. Use a single copy of CDC.

To add CDC to the default apps, put this in `app/user_apps.exs`:

```elixir
[include: [:goodbase_cdc]]
```

With `:only`, add `:goodbase_cdc` to the list. With `:exclude`, switch to `:only` and list all apps you want to keep, including both core apps and your product apps. The [selection rules](../../README.md#scoping-optional-apps) also cover environment overrides.

Run `mix deps.get` and `mix ecto.migrate` from `app/` with the same selection used to build the release.

## Host Configuration

Upstream config registers the CDC migrations on `GoodBase.Repo` when the app is active. Capture stays disabled until you set `enabled: true`. Register the bundled runtime alongside any existing entries in `app/config/user_app.exs`:

```elixir
config :goodbase, :extra_plugins,
  cdc: %{
    id: "goodbase.cdc",
    app: :goodbase_cdc,
    entry: GoodBase.CDC.Plugin,
    activation: :installation,
    grants: [],
    allowed_kinds: [:workload_source, :pgflow_group, :runtime]
  }
```

1. Provision a dedicated publication and permanent logical slot. Check [replica identity](#publication-and-replica-identity) and set a finite WAL retention budget.
2. Configure the stream, publication, slot, tables and destinations under `config :goodbase_cdc, GoodBase.CDC`. See the [webhook example](#example-contract) and [Realtime setup](../goodbase_realtime/README.md). Supply `:connection` in `app/config/user_app.runtime.exs` with a dedicated non-superuser replication login, peer-verified TLS and access to `pg_control_system()` on the same database as `GoodBase.Repo`.
3. Set `enabled: true` when ready. If you restrict `GOODBASE_WORKLOADS`, include `goodbase_cdc` on capture nodes. Run one reader per slot and set `reader: false` on additional polling nodes. Monitor slot progress and retained WAL even while capture is stopped.

For [triggers](TRIGGERS.md), select `goodbase:pgflow` on workers. The CDC registration supplies the action job. Configure `GoodBase.Authorization.Execution` in the host for `Triggers.Service`.

## Disabling CDC

Stop readers and drain outstanding work before removing admission and CDC routes. Keep the app selected while its migrations are needed. Preserve stream state and monitor retained WAL during the outage. Confirm slot continuity before resuming capture. See [operations and recovery](#operations-and-recovery).

## Example contract

This example routes order status changes without buyer details, assuming immutable, non-null account ownership enforced in PostgreSQL.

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

Supply replication credentials through runtime secrets. Without webhooks, remove the webhook settings and configure a product destination (for example `destinations: [audit: MyApp.Audit]`). Empty routes, repeated destination IDs per operation, unknown fields, ambiguous table names, and invalid operation names are rejected at startup.

## Publication and replica identity

Provision publications and slots explicitly through product migrations and operator setup. Never publish all tables. The example below uses a unique index eligible for [replica identity](https://www.postgresql.org/docs/current/logical-replication-publication.html) with both columns declared `NOT NULL`.

```sql
CREATE UNIQUE INDEX orders_cdc_identity ON public.orders (account_id, id);
ALTER TABLE public.orders REPLICA IDENTITY USING INDEX orders_cdc_identity;
CREATE PUBLICATION shop_orders FOR TABLE public.orders
  WITH (publish = 'insert, update, delete');
SELECT * FROM pg_create_logical_replication_slot('shop_prod_cdc', 'pgoutput');
```

Create the slot once after publication setup and record its consistent point; capture starts there with no historical snapshot. Require logical WAL, available senders and slots, a direct TLS replication connection, and a dedicated non-superuser replication login. Exclude CDC, webhook, job, and other infrastructure tables to avoid feedback loops. Publication flags apply across tables, so validate replica identity for every published update/delete even if a local rule ignores that operation.

| Operation | Route and project from | Requirement |
| --- | --- | --- |
| Insert | New tuple | Account and declared key present |
| Update | New tuple | Apply the table ownership policy before routing |
| Delete | Old identity or full old tuple | Account, key and every selected field available there |

`DEFAULT` with an ID-only primary key cannot route deletes by account. Prefer a unique identity index for narrow deletes; `FULL` exposes more old fields at higher WAL cost, and `NOTHING` is unsuitable for published updates/deletes. For updates without an old image, enforce immutable account ownership in PostgreSQL (for example with a trigger) or use `FULL` and compare both images. Never infer past ownership by querying today's row.

Tables default to `ownership: :immutable` and reject transfers. For `ownership: :transferable`, require `FULL` (or verified equivalent source guarantees) so updates supply both old and new account IDs and deletes supply the old ID. On a transfer, CDC atomically persists one metadata-only invalidation per affected account and configured realtime resource without identifying the other account, and skips ordinary update routes (including webhooks and triggers).

## Operations and recovery

Default to bounded WAL retention to protect database availability. Operators set and verify a finite PostgreSQL retention budget for the deployment; Goodbase reports the effective policy and alerts on mismatches without changing cluster settings automatically. Never silently recreate a slot or advance past missing work.

Monitor slot activity, `wal_status`, bytes from current WAL to `confirmed_flush_lsn` and `restart_lsn`, free disk, reader failures, and last successful handoff. Track oldest pending age, counts, retries, and rejections per destination separately from webhook delivery failures.

| Failure | Response |
| --- | --- |
| Reader or Repo unavailable | Restore connectivity, resume the same slot, and verify lag falls. Replays hit receipts. |
| Bad tuple, routing violation or schema drift | Stop progress, alert with stream and position, repair decoder/config, and replay. Never skip silently. |
| Destination outage | Continue capture while storage permits. Repair, requeue, and monitor backlog. Pause source writes if storage is threatened. |
| Slot missing, lost, externally advanced or failover continuity uncertain | Fence readers and writes, preserve pending work, and verify source lineage, retained WAL, and receipt consistency. Resume only with proven continuity; otherwise record the gap, reconcile against an authoritative audit log or snapshot, and establish a new slot and generation before resuming writes. |
| Planned disable or removal | Quiesce writes, drain capture and deliveries, stop the reader, verify ownership, and explicitly retire the slot and publication if dedicated. Disabling the app alone retains WAL. |

### Destination recovery

When continuity cannot be proven, persist the gap and track recovery independently for each affected destination. Webhooks and triggers default to manual review; realtime can invalidate affected resources once reads are consistent; product adapters may rebuild derived state from an authoritative snapshot (restoring current state only, never synthesizing historical external actions). Require explicit operator resolution of unrecoverable loss before closing the gap.

### Recovery permissions and audit

Products assign `cdc:view`, `cdc:replay`, and `cdc:manage` to roles (defaulting to installation administrators only). Account grants permit inspection and replay of that account's failed work only; stream administration, gap resolution, and terminal discard require installation-level `cdc:manage`. Require explicit confirmation for destructive operations and audit every replay, recovery, and discard with actor, reason, timestamp, affected identifiers, and outcome (excluding payloads and credentials).

## Verification

From `app/`, run `GOODBASE_APPS=all mix test apps/goodbase_cdc/test` for the standard suite. This override selects every app for that command. The suite registers its own CDC entry. Use a [disposable logical replication database](docs/cdc/wave3-integration.md) for tests tagged `:logical`.
