# Goodbase Observability

**Alpha.** Collection is off by default. `just bench check` limits
what its handler costs a caller, but nothing measures its effect on a whole
request, so watch p95 latency when you turn it on.

Core emits `[:goodbase, :operation, :start | :stop | :exception]` events even
when this app is absent. This app records every operation a unit in the
feature catalog names (see `GoodBase.Features`), up to 32. Turn one off with
`config :goodbase, GoodBase.Features, observe: %{"orders.checkout" => false}`.
Other operations, other revisions and impersonated calls are ignored, so only
catalog names reach storage. Only use constant names. Pass `classify: fun` to
`GoodBase.Instrumentation.operation/4` to distinguish expected errors from
operational failures. Subscribers run on the caller. Keep I/O out of handlers.

This opt-in app registers `goodbase.operation.stop.count` and
`goodbase.operation.exception.count` in `GoodBaseWeb.Telemetry`, tagged with
the operation, its revision and the outcome. With verified storage, it also
collects per-minute totals and latency histograms in memory for each observed
operation and each of the eight outcomes: success, accepted, invalid,
rejected, cancelled, failed, unknown and exception. The writer commits each
closed minute with one heartbeat per observed operation, even when it had no
calls, and a receipt. A minute's batch holds at most 256 KiB.

It retries the same batch after an uncertain commit. The collector keeps five
more minutes and records evictions as losses. It keeps up to 32 loss intervals
and merges the oldest two on overflow. On graceful shutdown the writer has up
to two seconds to drain the queue and save the current minute as partial. A
crash or timeout can lose unconfirmed data. Inspect
`GoodBase.Observability.Collector.status/0` and
`GoodBase.Observability.Writer.status/0` without draining their queues.

## Turn it on in development

Run this from `app/`, then restart the server:

```sh
mix goodbase.observability.setup
mix phx.server
```

The first run warns that your own app is configured but not available, because
it compiles only Goodbase and Observability. The command finishes in your full
selection. It reads your configuration and the development database before it
changes anything, then:

1. selects `:goodbase_observability` in `app/user_apps.exs`;
2. admits the plugin in `app/config/user_app.exs` and turns collection on
   for `:dev` only, with a new target ID and epoch;
3. creates the `goodbase_observability` schema in the development database,
   marks it with those IDs and applies its migrations;
4. activates the plugin installation.

Each minute is written once it closes, so the first one appears a minute or
two after the restart. Sign in as a superadmin and open **Admin →
Observability**. These are the lines it adds to `app/config/user_app.exs`,
with two new UUIDs in place of the placeholders, and `import Config` only when
the file lacks it:

```elixir
import Config

# Observability, from mix goodbase.observability.setup. It runs in :dev only.
# apps/goodbase_observability/README.md explains turning it on in a release.
if config_env() == :dev do
  config :goodbase, :extra_plugins,
    observability: %{
      id: "goodbase.observability",
      app: :goodbase_observability,
      entry: GoodBase.Observability.Plugin,
      activation: :installation,
      grants: [],
      placements: %{"metrics" => :web},
      allowed_kinds: [:workload_source, :runtime, :admin_router, :admin_navigation]
    }

  config :goodbase_observability, GoodBase.Observability,
    enabled: true,
    target_id: "TARGET-UUID",
    epoch: "EPOCH-UUID"
end
```

Everything it adds applies to `:dev` only, so tests and releases build without
the plugin. The IDs are not secrets, so commit both files. A teammate who runs
the same command gets the same target in their own database. The command
writes no secrets.

Running it again is safe. It keeps the target, the epoch and every recorded
minute, says which steps were already done, and changes nothing that is. It
also finishes a run that stopped partway. It edits `app/user_apps.exs` only
when the file is a plain keyword list that doesn't exclude the app. Otherwise
it says what to change and leaves the file alone. After writing a file, it reads
the configuration back and restores the file if a later file, such as
`config/user_app.dev.exs`, overrides the settings.

It stops and names the fix when it finds one of these. It checks all but
pending migrations before it writes a file.

| It reports | Means | Fix |
| --- | --- | --- |
| belongs to another target | The database already has a `goodbase_observability` schema with other IDs. | If it is this app's database, put the IDs it prints in `app/config/user_app.exs`. Otherwise fix `DATABASE_URL`. |
| fenced | The target was moved or removed. Nothing may write to it. | Follow the rollback in [CUTOVER.md](CUTOVER.md). In development you may drop the schema instead, losing its history. |
| a separate database | `OBSERVABILITY_STORAGE=database` is set. | Follow [Provision one target](#provision-one-target). |
| Only one of target_id and epoch | Half a target is configured. | Restore the missing ID, or remove both to start a new target. |
| no Goodbase tables or pending migrations | The app's own database isn't ready. | Run `mix ecto.setup` or `mix ecto.migrate`. |

To turn collection off again, set `enabled: false` in that `:dev` block and
restart. Use a distinct `GOODBASE_BUILD_ID` at compile time for each build you
compare. `TELEMETRY_ENABLED=false` keeps the metrics unregistered, and the
command refuses to finish while it is set. Neither selecting the package nor
`GOODBASE_APPS=all` turns collection on.

## Turn it on in a release with a shared database

Select the app in `app/user_apps.exs`, for example `[include: [:goodbase_observability]]`. The
development command already does this. The endpoint compiles the admission, so
a release needs it outside the `:dev` block. Add this to
`app/config/user_app.exs`:

```elixir
import Config

config :goodbase, :extra_plugins,
  observability: %{
    id: "goodbase.observability",
    app: :goodbase_observability,
    entry: GoodBase.Observability.Plugin,
    activation: :installation,
    grants: [],
    placements: %{"metrics" => :web},
    allowed_kinds: [:workload_source, :runtime, :admin_router, :admin_navigation]
  }
```

Then set `config :goodbase_observability, GoodBase.Observability, enabled: true`
for that environment, for example in `config/user_app.prod.exs`. Production
gets its own IDs, never the development ones. Generate two UUIDs once per
installation, for example with `uuidgen`, and set them as
`OBSERVABILITY_TARGET_ID` and `OBSERVABILITY_EPOCH` on every node.

A release that runs any plugin also needs `GOODBASE_PROVIDER_DEADLINE_MS`, the
time your host gives a node to stop, and `GOODBASE_HOST_SHUTDOWN_MS`, the part
of it the app itself needs. Without them the host migration stops with
"invalid plugin runtime.provider_deadline_ms".

While `enabled` is true, `bin/migrate` also creates and migrates the
Observability schema in the app's database, so a deployment needs no extra
step. The target settings must therefore reach the job that runs
`bin/migrate`, as well as every node. If the settings are invalid, or the
target is fenced, unreachable or belongs to another installation, `bin/migrate`
fails before rollout and names the fix. To deploy without metrics meanwhile,
set `enabled: false`. To run the step yourself instead, set
`config :goodbase, :extra_release_tasks, observability: false`.

To create the schema before you enable collection, or to apply a new migration
while collection is paused, run this after the host migration. It returns
`:created`, `:migrated` or `:unchanged`, and coordinated deployments supply the
same signed intent as the host migration:

```sh
bin/goodbase eval 'IO.inspect(GoodBase.Observability.Release.setup())'
```

Then follow the
[host admission procedure](../../../docs/extensibility/plugins.md): run
`bin/goodbase eval 'GoodBase.Release.check_plugins!()'` before rollout and
`bin/goodbase eval 'GoodBase.Release.sync_plugins!()'` after every node runs
the verified release. Coordinated deployments use signed postdeploy instead.
Check the [runtime diagnostics](#diagnose-missing-minutes) after the first
full minute.

## Provision one target

Use these steps for a separate database, or to provision by hand. Set
`OBSERVABILITY_STORAGE` on deployment and runtime nodes:

| Mode | Database | Runtime pool |
| --- | --- | --- |
| `shared` (default) | Primary | Existing `GoodBase.Repo` |
| `pool` | Primary | Two additional connections per node |
| `database` | Separate PostgreSQL database | Five connections per node |

The same three values, as atoms or strings, also work as `:storage` in
`config :goodbase_observability, GoodBase.Observability`, which wins over the
variable. Any other value stops storage with an error naming `:storage`.

Count every node that starts the runtime, including maintenance nodes and
both generations during a rollout. Four nodes running `pool` need eight extra
primary connections, or 16 during a full overlap. With `database` those same
nodes need 20 or 40 connections on the metrics database. Leave room for host
pools, migrations, monitoring and emergency access. A separate pool isolates
checkout waits but still competes for database CPU, disk and WAL. A separate
database on the same server also shares those resources.

Only `database` accepts and requires `OBSERVABILITY_DATABASE_URL`. Use the
migration role for deployment and a separate runtime role with schema usage
and read access for verification. Keep credentials out of command arguments.
Apply the [role grants](ROLES.md) for every task the node runs. Retention
also needs the epoch lock, even on a node with no collector.
Set `pool_size` on `GoodBase.Observability.Repo` to change a dedicated pool.
If you configure `ssl:` explicitly, omit `?ssl=` in the URL. The Repo strips
a matching option before Ecto sees it and rejects conflicting settings.

Generate two UUIDs once and store them as `OBSERVABILITY_TARGET_ID` and
`OBSERVABILITY_EPOCH`. In the chosen database, use the migration role to
create an empty schema. Substitute the UUIDs below (either case). The runner
checks the comment and refuses unrelated objects before creating its ledger.

```sql
CREATE SCHEMA goodbase_observability;
COMMENT ON SCHEMA goodbase_observability IS 'goodbase_observability:<target_id>:<epoch>';
```

After the host migration, run these commands from `app/`. For coordinated
deployments, supply the same signed intent as the host migration.

```sh
mix goodbase.observability status
mix goodbase.observability migrate
mix goodbase.observability verify
```

Once the target exists and `enabled` is true, `bin/migrate` applies later
migrations to it in every mode. It never creates a separate database's schema.
For a packaged release, use `bin/goodbase eval 'GoodBase.Observability.Release.migrate()'`
and `bin/goodbase eval 'GoodBase.Observability.Release.verify()'` instead.
Inspect the target with `bin/goodbase eval 'IO.inspect(GoodBase.Observability.Release.status())'`.
`pending` means an empty pinned schema or a verified predecessor needs a
migration. `ready` requires the expected identity, epoch, contract version,
migration prefix, primary keys, validated checks and report index. Later
additive migrations can retain contract version 1. Raise the contract version
only after retiring readers and writers that require the old layout. Rolling
back host code leaves metrics history in place.

## Runtime health and fencing

`GoodBase.Observability.Storage.health/0` reports `status`, `last_verified_at`
and `retrying`. Nodes verify every 30 seconds and log status changes. A
connection outage blocks transactions but preserves the running collector's
bounded queue. A confirmed fence or incompatible target stops the collector.
Recovery starts a new collector with partial coverage for its first minute.

Use `Storage.write_transaction/1` for metrics writes. It rechecks the target,
epoch, version and fence under a `FOR SHARE NOWAIT` lock before invoking the
callback. PostgreSQL requires `SELECT` and update privilege on at least one
column for this lock. Grant a writer `UPDATE (singleton)` on `storage_info`,
not permission to change the identity or fence. Read-only verification needs
neither that grant nor access to the `public` schema.

The all-zero collector UUID marks installation-wide `restore`, `cutover` or
`outage` intervals. Individual collectors record `loss` or `outage`. The
second migration defaults pre-existing intervals to `loss`.

## Diagnose missing minutes

Run this on each serving node. `rpc` inspects the live VM. `eval` starts a
different VM and cannot report the running collector's state.

```sh
bin/goodbase rpc 'alias GoodBase.Observability.{Storage, Collector, Writer}
IO.inspect(Storage.health())
for mod <- [Collector, Writer], do: IO.inspect(if(Process.whereis(mod), do: mod.status(), else: :stopped), label: inspect(mod))'
```

| Observation | Next check |
| --- | --- |
| `:disabled` | Check installation sync, runtime placement, both UUIDs and the mode-specific Repo settings. Counters alone do not prove persistence. |
| `:pending` | Check the intended target and that `enabled` was true when `bin/migrate` ran, then run the separate migration with the deployment role. |
| `:wrong_target`, `:fenced` or `:incompatible_schema` | Stop the rollout. Compare the deployment record, schema, epoch and build. Never clear a fence to silence an alert. |
| `:unavailable` or an open writer circuit | Check connectivity, permissions and pool headroom. Watch `queued` and `evictions` while the writer retries. Do not restart to clear the queue. |
| `:ready` with stopped collector | Check `enabled` and `TELEMETRY_ENABLED`. Storage and retention can run without collection. |
| `:capacity` on the writer | Check retention and physical size. Raising the live row budget alone cannot fix a full disk. |

After recovery, confirm new heartbeats on every expected node, a draining
queue and no further drops. Review gaps separately. A healthy writer now
cannot establish coverage during the incident.

## Capacity and coverage

Set `OBSERVABILITY_NODE_ID` to a stable, unique infrastructure identifier per
serving node (up to 255 bytes). `OBSERVABILITY_ROLLOUT_ID` identifies a rollout
(up to 128 bytes). Omitted labels become `unknown`. Two collectors reporting
the same known node and minute invalidate that minute. The first write stands.

Keep retention on at least one node running the metrics runtime, even when
collection is off. The default `GOODBASE_WORKLOADS=all` includes it. If you
restrict [workloads](../../../docs/operations/workloads.md), append
`goodbase_observability:retention` to the node's explicit list, for example
`goodbase_web,goodbase_observability:retention`. Restart after changing it.
The worker removes up to 1,000 expired records per
transaction after seven days. Check `GoodBase.Observability.Retention.health/0`.
A missing checkpoint or one older than five minutes reports `:stale`.
Storage logs a warning when maintenance becomes stale. Check clock sync if
you see `:clock_skew`. The worker suspends deletion when clocks disagree by
more than five seconds or the checkpoint lies in the future.
Grant maintenance workers `UPDATE (singleton)` on `storage_info` in addition
to read access, delete access on the four history tables and update access on
capacity. A successful schema verification does not exercise cleanup.

Set `:max_rows` alongside `:enabled` to size storage. It defaults to 5,000,000
minute rows, and both byte limits follow it unless you set them yourself.
`:max_physical_bytes` caps PostgreSQL relations, including indexes and TOAST,
at 2,048 bytes per row plus 16 MiB, divided by 0.95: about 10.1 GiB by
default. `:max_bytes` caps the estimated live data that the accounting
triggers charge, 2,048 bytes per minute row and 512 per receipt, by the same
rule: about 12.6 GiB by default, which is an estimate and not disk use. A
minute row measured 922 to 1,842 physical bytes on PostgreSQL 17, including
80-byte subjects, its receipts and the space retention leaves before
autovacuum reuses it, so the row limit stops writes first. Set either byte
limit only for a stricter cap. Writers reserve the last 5% of each byte budget
for loss records. Cleanup releases live capacity immediately. If the physical
limit still blocks writes, check table and index bloat before raising
the limit. Monitor disk and WAL separately. Run the observability migration
before upgrading writers. It installs accounting triggers and backfills the
live estimate from existing history.

`GoodBase.Observability.summary(scope, opts)` checks current superadmin access
in the host database. It defaults to the last closed hour and current build.
Pass `:start` and `:end` as UTC minute boundaries up to seven days apart,
`:builds` as one or two labels and `:expected_nodes` only when an independent
roster covers those builds for the whole interval. Without a roster, observed
attempts cannot establish complete coverage. Check historical `:coverage`
separately from current `:service` and `:retention`. Expired minutes stay
partial even if cleanup has yet to remove them. Call outside host transactions
to avoid `{:error, :nested_transaction}`. Retry `{:error, :busy}` later.

## Read an operation

After syncing the installation, open **Admin → Observability** at
`/admin/observability` and choose the operation. The list holds every operation
a catalog unit names. One marked "not observed" is turned off with `observe` or
past the 32-operation limit, and its history stays readable. The page checks
access on refresh, URL changes and every 15 seconds while idle.

Each minute of a build is in one of three states:

- **Recorded**: the build wrote a heartbeat for the operation, even with no
  calls.
- **Not recorded**: its collectors ran but wrote heartbeats only for other
  operations.
- **No collector**: it wrote no heartbeat at all.

The chart shows calls as bars, no calls as a low line, not recorded as a dashed
top and no collector as a shaded column. Coverage gaps name the same reasons.
A minute counts once a full minute has passed since it closed, so the writer's
normal flush delay never reads as a missing collector.

### Compare builds

Choose **Concurrent** for builds serving traffic at the same time. It compares
only complete minutes with eligible attempts on both builds. **Before / after**
pairs minutes equally far from a manual rollout time, excluding mixed minutes.
The first build is the baseline. Totals show the whole selected interval, while
changes use only matched samples. The form never supplies the expected roster.
Set `expected_nodes: ["web-1", "web-2"]` alongside `enabled: true` only if
that independent roster applies throughout the selectable history. Omit it
when the fleet varies. Unknown coverage suppresses changes.

The report keeps the full window marked partial even when a rollout comparison
is possible. Only a partial heartbeat in the minute immediately before or after
the manual boundary can be set aside. Every expected node must still report.
Both halves of the affected pair are excluded. A missing node, recorded loss,
cutover, restore, or partial minute elsewhere still blocks the comparison.
Open **Coverage gaps** to see exact UTC intervals and reasons (`:gaps` in the
summary), even when the chart groups minutes into hours.

Failure rate needs at least 100 eligible attempts on each side. Successful
p95 needs at least 100 timed successes on each side. Neither threshold proves
significance. The p95 change compares histogram upper bounds. For example,
100 ms and 100.001 ms land in bins ending at 100 ms and 125 ms. The 25 ms
change in bounds does not measure the exact change in latency. Overflow hides
only the p95 change. Open **Attempts and
coverage by interval** for the counts and coverage behind the chart.
See [Move observability storage](CUTOVER.md) for the switch and rollback.

### Counts for the units report

When this app is selected, `config/config.exs` registers
`GoodBase.Observability.Counts` as the `GoodBase.Features` counts provider. It
reads up to 32 operations in one query and returns, per operation, buckets with
coverage, the window's p95 and the minutes recorded, not recorded and without a
collector. It returns `{:error, :not_configured}` until a valid storage target is
set, and `{:error, :unavailable}` when storage is unavailable or another report
holds the report lock for more than 2 seconds. Without `expected_nodes`, a node
that stops while another keeps writing goes unnoticed. A week of counts exceeds
the 4.5 second limit, so ask for at most a day.

### Investigate a build in Runtime

After Runtime there [captures units](../../../docs/runtime/production.md#capture-a-units-operation),
set `config :goodbase_observability, runtime_examples: true` in
`app/config/user_app.exs`. Leave it unset to hide the action. The filters
name the report's operation, and Runtime has examples only of units its policy
captures. For each known
build with observations, **Investigate in Runtime** copies filters for the
Runtime CLI. Before / after uses the corresponding side of the rollout.
Concurrent uses the whole window, including unmatched minutes.

The report never contacts Runtime. The CLI supplies its own account and
credentials. Copying filters grants no access, starts no capture and writes
no incident detail to the metrics database.

## Pause or remove Observability

1. To pause collection, set `enabled: false` and roll out the change. Follow
   the [shutdown budget check](../../../docs/extensibility/plugin-activation.md#replacement-and-removal).
   Confirm the last receipts and record any missing minutes. Leave retention
   running if the seven-day cleanup policy must continue.
2. For removal, pause, drain and [fence the target](CUTOVER.md#pause-drain-and-fence).
   Record its identity and last confirmed minutes outside the database. Arrange
   a retention owner for the remaining data. No app worker cleans it up after removal.
3. Remove the admission, app and Repo settings, explicit workload tokens and
   app selection together. Remove metrics-only
   environment variables. Build into a fresh directory. `mix release --overwrite`
   can leave an excluded package in `lib/`. Repeat host checks and sync.
4. Confirm the report returns 404 for a superadmin, the runtime is absent,
   receipts stop and invitations still work. Host rollback does not delete
   the schema. Preserve it for the approved retention period. To resume from
   a fenced target, follow the [rollback procedure](CUTOVER.md).
