# Goodbase CDC (`goodbase_cdc`)

`goodbase_cdc` provides PostgreSQL logical replication change data capture, account-scoped routing, and authorized PgFlow triggers for Goodbase.

## Installation

CDC ships in the Goodbase umbrella. If you previously installed the standalone package, remove its Git dependency and keep your existing migration history and stream configuration. Run only one copy of CDC.

To add CDC to the default apps, put this in `app/user_apps.exs`:

```elixir
[include: [:goodbase_cdc]]
```

If you use `:only`, add `:goodbase_cdc` to the list. If you use `:exclude`, switch to `:only` and list every app you want to keep, including both core apps and your product apps. The [selection rules](../../core/umbrella.md#scoping-optional-apps) also document environment overrides.

Run `mix deps.get` and `mix ecto.migrate` from `app/` with the same app selection that builds your release.

## Host configuration

Upstream configuration registers the CDC migrations on `GoodBase.Repo` when the app is active. Capture stays disabled until you set `enabled: true`. Register the bundled runtime alongside any existing entries in `app/config/user_app.exs`:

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

1. Provision a dedicated publication and a permanent logical replication slot. Check the [replica identity rules](#publication-and-replica-identity) and set a finite WAL retention budget.
2. Configure the stream, publication, slot, tables, and destinations under `config :goodbase_cdc, GoodBase.CDC`. See the [webhook example](#example-contract) and [Realtime setup](../realtime.md). Supply `:connection` in `app/config/user_app.runtime.exs` with a dedicated non-superuser replication login, peer-verified TLS, and access to `pg_control_system()` on the same database as `GoodBase.Repo`.
3. Set `enabled: true` when you are ready to capture changes. If you restrict `GOODBASE_WORKLOADS`, include `goodbase_cdc` on capture nodes. Run one reader per slot and set `reader: false` on additional polling nodes. Monitor slot progress and retained WAL even while capture is stopped.

For [triggers](triggers.md), select `goodbase:pgflow` on worker nodes. The CDC plugin registration supplies `GoodBase.CDC.Triggers.ActionJob`. For [service execution](service-workflows.md), configure `GoodBase.ServiceAccounts` with `resolvers: [cdc: GoodBase.CDC.Triggers.Service]` and allowlisted `safe_permissions`, and list eligible target modules under `config :goodbase_cdc, GoodBase.CDC.Triggers.Service`.

## Disabling CDC

Stop readers and drain outstanding work before removing plugin admission and CDC routes. Keep the app selected while its migrations remain in use. Preserve stream state and monitor retained WAL during the outage. Confirm slot continuity before resuming capture. See [operations and recovery](#operations-and-recovery).

## Example contract

This example routes order status changes without buyer details. It assumes PostgreSQL enforces immutable, non-null account ownership.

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

Supply replication credentials through runtime secrets. If you do not use webhooks, remove the webhook settings and configure a product destination such as `destinations: [audit: MyApp.Audit]`. Startup validation rejects empty routes, repeated destination IDs per operation, unknown fields, ambiguous table names, and invalid operation names.

### Delivery order

Work for a destination has no guaranteed order by default. To deliver changes to one record in commit order, add `ordering` to the route:

```elixir
update: [fields: ["id", "status"], routes: [audit: [fields: ["id", "status"], ordering: {:key, [:id]}]]]
```

The dispatcher then holds a change until every earlier change with the same stream, destination, account, and key has finished. A quarantined change blocks its key until you replay or discard it. Other keys continue. Ordering covers acceptance by the destination adapter, so it does not order webhook HTTP deliveries or job completion.

Key columns must be `NOT NULL` and use a UUID, integer, `text`, or `varchar` type. If the publication includes updates, or a delete route uses the key, the columns must also be part of the replica identity. An update cannot change a key column. Use the same key for every operation on a table that routes to that destination. Realtime invalidation routes do not support ordering. Drain outstanding work before you change a key.

## Publication and replica identity

Provision publications and slots explicitly through product migrations and operator setup. Never publish all tables. The example below creates a unique index eligible for [replica identity](https://www.postgresql.org/docs/current/logical-replication-publication.html) where both columns are declared `NOT NULL`.

```sql
CREATE UNIQUE INDEX orders_cdc_identity ON public.orders (account_id, id);
ALTER TABLE public.orders REPLICA IDENTITY USING INDEX orders_cdc_identity;
CREATE PUBLICATION shop_orders FOR TABLE public.orders
  WITH (publish = 'insert, update, delete');
SELECT * FROM pg_create_logical_replication_slot('shop_prod_cdc', 'pgoutput');
```

Create the slot once after publication setup and record its consistent point. Capture starts at that point with no historical snapshot. Require logical WAL, available senders and slots, a direct TLS replication connection, and a dedicated non-superuser replication login. Exclude CDC, webhook, job, and other infrastructure tables to avoid feedback loops. Publication flags apply across tables, so validate replica identity for every published update and delete even if a local rule ignores that operation.

| Operation | Route and project from | Requirement |
| --- | --- | --- |
| Insert | New tuple | Account and declared key must be present. |
| Update | New tuple | Apply the table ownership policy before routing. |
| Delete | Old identity or full old tuple | Account, key, and every selected field must be available in the old image. |

`DEFAULT` with an ID-only primary key cannot route deletes by account. Prefer a unique identity index for narrow deletes. `FULL` exposes more old fields at higher WAL cost, and `NOTHING` is unsuitable for published updates or deletes. For updates without an old image, enforce immutable account ownership in PostgreSQL, for example with a trigger, or use `FULL` and compare both images. Never infer past ownership by querying today's row.

Tables default to `ownership: :immutable` and reject account transfers. For `ownership: :transferable`, require `FULL` or equivalent verified source guarantees so updates supply both old and new account IDs and deletes supply the old ID. On a transfer, CDC atomically persists one metadata-only invalidation for each affected account and configured realtime resource without identifying the other account, and skips ordinary update routes including webhooks and triggers.

## Operations and recovery

Never silently recreate a slot or advance past missing work.

### WAL retention

CDC defaults to `retention: :bounded` and refuses to start capture unless PostgreSQL's `max_slot_wal_keep_size` is a finite, nonzero value. Size it from your peak WAL rate and the longest reader outage you can tolerate. The limit protects the database, but PostgreSQL can invalidate the slot when retained WAL exceeds it. Goodbase never changes this cluster setting.

To keep WAL until the reader catches up, set `max_slot_wal_keep_size` to `-1` and configure `retention: :unbounded` with a `:disk_monitor`. A stopped reader can then fill the disk and interrupt writes. The monitor is a zero-argument function that returns the free bytes and the estimated seconds until the disk is full:

```elixir
config :goodbase_cdc, GoodBase.CDC,
  retention: :unbounded,
  disk_monitor: &MyApp.Disk.cdc_status/0
  # returns %{free_bytes: 50_000_000_000, seconds_left: 86_400}
```

You can also set `:disk_monitor` with bounded retention. CDC logs an error when `seconds_left` falls below `:response_seconds`, which defaults to 3,600.

### Limits and alerts

Set these keys under `config :goodbase_cdc, GoodBase.CDC`. The monitor samples every 10 seconds, logs a warning at the first alert threshold and an error at the second, and emits telemetry under `[:goodbase, :cdc, ...]`.

| Key | Default | Meaning |
| --- | --- | --- |
| `:inactive` | `{30, 120}` | Seconds the slot has had no active reader. |
| `:capture` | `{30, 300}` | Seconds that capture lag has stayed above `:idle_bytes`. |
| `:idle_bytes` | 16 MiB | Lag that does not count as a backlog. |
| `:pending` | `{60, 900}` | Age in seconds of a destination's oldest pending work. |
| `:wal` | `{50, 80}` | Percentage of a finite WAL budget in use. |
| `:warn_changes`, `:warn_bytes` | 10,000 and 10 MiB | Log a warning when a source transaction exceeds either size. |
| `:max_changes`, `:max_bytes` | 100,000 and 100 MiB | Fail the handoff when a source transaction exceeds either limit. Capture cannot pass that transaction until you raise the limit. |
| `:attempts` | 10 | Delivery attempts before CDC quarantines the work. Permanent rejections skip the retries. |
| `:retry_base`, `:retry_cap` | 5 and 900 | First and maximum retry delay in seconds. The delay doubles each time, with jitter. |
| `:retention_hours` | 24 | Hours to keep captured payloads after all their work finishes. |
| `:review_days` | 30 | Days before unresolved quarantined work logs an error. CDC never deletes that work automatically. |

Byte limits measure the field data stored for destinations. They do not limit decoder memory, so split bulk writes at the source.

### Monitoring and failures

Monitor slot activity, `wal_status`, bytes from current WAL to `confirmed_flush_lsn` and `restart_lsn`, free disk space, reader failures, and the last successful handoff. Track oldest pending age, counts, retries, and rejections for each destination separately from webhook delivery failures.

| Failure | Response |
| --- | --- |
| Reader or Repo unavailable | Restore connectivity, resume the same slot, and verify that lag falls. Replays match existing receipts. |
| Bad tuple, routing violation, or schema drift | Stop progress, alert with the stream and position, repair the decoder or configuration, and replay. Never skip silently. |
| Destination outage | Continue capture while storage permits. Repair the destination, requeue failed work, and monitor the backlog. Pause source writes if storage is threatened. |
| Slot missing, lost, externally advanced, or failover continuity uncertain | Fence readers and writes, preserve pending work, and verify source lineage, retained WAL, and receipt consistency. Resume only with proven continuity. Otherwise record the gap, reconcile against an authoritative audit log or snapshot, and create a new slot and stream generation before resuming writes. |
| Planned disable or removal | Quiesce writes, drain capture and deliveries, stop the reader, verify ownership, and explicitly retire the slot and publication if they are dedicated. Disabling the app alone still retains WAL. |

### Destination recovery

When continuity cannot be proven, persist the gap and track recovery independently for each affected destination. Webhooks and triggers default to manual review. Realtime can invalidate affected resources once reads are consistent. Product adapters may rebuild derived state from an authoritative snapshot, restoring current state only and never synthesizing historical external actions. Require explicit operator resolution of unrecoverable loss before closing the gap.

### Recovery permissions and audit

Register `GoodBase.CDC.Permissions` under `:extra_permission_features` to add `cdc:view`, `cdc:replay`, and `cdc:manage` to the permission catalog. None of these permissions ship on default roles. Account roles with `cdc:view` and `cdc:replay` can inspect and replay that account's failed work. `cdc:manage` authorizes account-scoped trigger grants, revocations, and backfills. Installation-wide stream administration, gap tracking and resolution, and terminal discard in `GoodBase.CDC.Recovery` require a verified installation superadmin, and destructive operations require `:confirm`. Goodbase audits every replay, recovery action, and discard with the actor, reason, timestamp, affected identifiers, and outcome, excluding payloads and credentials.

## Verification

From `app/`, run `GOODBASE_APPS=all mix test apps/goodbase_cdc/test` for the standard suite. That environment override selects every app for the command, and the suite registers its own CDC entry. Use a [disposable logical replication database](integration-testing.md) for tests tagged `:logical`.
