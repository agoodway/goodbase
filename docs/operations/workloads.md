# Run web and PgFlow workers separately

Use the same release and PostgreSQL database for both roles. Set
`GOODBASE_WORKLOADS=goodbase:pgflow` on workers and `GOODBASE_WORKLOADS=goodbase_web`
on web nodes. Prepare the job definitions before sending traffic to web nodes.
PostgreSQL carries the jobs between nodes, so neither Erlang distribution nor
provider registration is required for this split.

## Choose what starts on each node

`GOODBASE_APPS` chooses which apps Mix includes. `GOODBASE_WORKLOADS` selects
conditional children of those apps once at boot, and changing it requires a
restart. Selection cannot install an app, enable a disabled feature, or turn on a
listener by itself. Only children that check placement follow the selector.

| `GOODBASE_WORKLOADS` | What the node selects |
| --- | --- |
| Unset or `all` | Every declared workload, subject to its usual settings |
| `none` | No conditional workloads. Repo, PubSub, settings, caches, discovery, and endpoint services for URLs and broadcasts remain available. |
| `goodbase_web` | The web listener when Phoenix requests a server |
| `goodbase:pgflow` | The core PgFlow consumer group, including downstream jobs assigned to it |
| `goodbase` | Every declared key owned by `:goodbase`, including `:pgflow` |
| `goodbase_web,goodbase:pgflow` | Both roles on one node |

Use exact, case-sensitive `app` or `app:name` tokens. Goodbase trims each token
and ignores duplicates. Empty input, trailing commas, unknown or excluded
workloads, and mixing `all` or `none` with other tokens fail boot. An app
selector includes all of that app's declared names, whereas a named selector
selects only that key. An app with only named declarations has no separate app
workload. For example, `GoodBase.Workloads.enabled?(:goodbase, :pgflow)` can be
`true` while `GoodBase.Workloads.enabled?(:goodbase)` is `false`.

## Prove the split on a disposable database

Start with the [development prerequisites](../getting-started.md) and fetched
dependencies. Run these commands from `app/` in a clean checkout. In each
terminal, export the same unused branch name. This targets `goodbase_ops4d1_dev`
on the local development Postgres server; pick a fresh name if that database
already exists. The example runs a real expired-checkpoint cleanup job.

```sh
export GOODBASE_APPS=goodbase,goodbase_web BRANCH_DB=ops4d1 MIX_ENV=dev
```

In terminal one, run migrations once and start the worker. Request a Phoenix
server on both roles so you can confirm that the worker suppresses its HTTP
listener.

```sh
mix ecto.create && mix ecto.migrate
GOODBASE_WORKLOADS=goodbase:pgflow PHX_SERVER=true PORT=4911 mix run --no-halt -e '
  false = Node.alive?()
  true = is_pid(Process.whereis(PgFlow.Supervisor))
  IO.puts(:worker_started)
'
```

The core migrations already compile this job. For a new job or flow, deploy its
migration or let the selected consumer finish preparing its definition first. A
producer with a Repo but no compiled definition can return
`{:error, {:flow_not_compiled, slug}}`. A running supervisor alone does not prove
that preparation succeeded.

After `worker_started` prints, run this query in `psql` against
`goodbase_ops4d1_dev` before starting the web node. Expect `durex_prune_expired`
and `elixir:GoodBase.Durex.PruneExpiredJob`. If the row is missing, check
migrations, worker startup errors, and the database name on both nodes. For
another queue, query its own expected steps and consumer.

```sql
SELECT s.step_slug, w.function_name
FROM pgflow.steps s JOIN pgflow.workers w ON w.queue_name = s.flow_slug
WHERE s.flow_slug = 'durex_prune_expired' AND w.stopped_at IS NULL;
```

In terminal two, start the web node and enqueue one job from that VM. The
assertions fail if Erlang distribution is active or if a local PgFlow supervisor
is running.

```sh
GOODBASE_WORKLOADS=goodbase_web PHX_SERVER=true PORT=4912 mix run --no-halt -e '
  false = Node.alive?()
  nil = Process.whereis(PgFlow.Supervisor)
  {:ok, id} = PgFlow.enqueue(GoodBase.Durex.PruneExpiredJob, %{})
  IO.puts(id)
'
```

In a third terminal, confirm HTTP 200 on the web node and a refused connection on
the worker. Substitute the printed UUID in `psql` and check for status `completed`
with zero deletions on the fresh database.

```sh
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:4912/users/log-in
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:4911/
```

```sql
SELECT status, output FROM pgflow.runs WHERE run_id = 'printed-uuid';
```

An enqueue receipt or an old worker row cannot prove active consumption. Confirm
that a new run completes before retiring existing consumers. To roll back, restore
the previous selectors and server settings, restart those nodes, and check that a
new run completes before stopping replacements. Stop both demo VMs before
continuing.

## Declare a downstream workload

For an active `:media` app that depends on `:goodbase`, place this module in
`apps/media/lib/media/workloads.ex`. Goodbase reads it before the app starts.
Return unique keys owned by the app using configuration only. Include the bare
`:media` atom only if the app has its own separate workload.

```elixir
defmodule Media.Workloads do
  @behaviour GoodBase.Workloads.Source
  @impl true
  def workloads, do: [{:media, :audio}, {:media, :video}]
end
```

Add `config :goodbase, :extra_workloads, media: Media.Workloads` to
`config/user_app.exs`. Include `media` in the build, then append
`GoodBase.Workloads.children(:media, :audio, [Media.Audio])` to your supervisor's
shared children. Selecting `media:audio` starts only the audio group, while
selecting `media` starts both names. Keep client processes outside the conditional
list.

To move a PgFlow job off the default group, use the same registration key for the
job and its consumer in `config/user_app.exs`:

```elixir
config :goodbase, :extra_pgflow_consumers, audio: {:media, :audio}
config :goodbase, :extra_pgflow_jobs, audio: [Media.Encode]
```

The same mapping also applies to `:extra_pgflow_flows`. Register the consumer
even for dynamic-only workers so the executor starts. Call
`GoodBase.PgFlow.start_worker(Media.Scan, workload: {:media, :audio})` after
boot; it returns `:disabled` on nodes that do not select that consumer.
`GoodBase.PgFlow.enabled?()` checks configuration, while
`GoodBase.PgFlow.consumer?({:media, :audio})` checks local workload selection as
well.

## Check optional consumers after a restart

When `PgFlow.WorkerSupervisor` restarts, PgFlow restores its static workers.
Workers that apps added dynamically with `GoodBase.PgFlow.start_worker/2` can stay
missing even while core jobs continue completing. Run
`PgFlow.check_worker(Media.Scan)` on the affected node, substituting each expected
worker module. If any check returns `nil`, restart the worker VM with the same
selectors. Confirm that a fresh job completes on each affected queue before
retiring another worker.

`goodbase_support:reminders` selects the workers that sweep and deliver
unanswered-chat reminders. A migration schedules `support_reminder_sweep` every
minute.

## Recurring schedules

Migrations register the recurring jobs. PgFlow runs them with `pg_cron` where
that extension is usable in the database, and otherwise with its own Elixir
scheduler. The Elixir scheduler runs on every node that starts a PgFlow
consumer. Row locks keep nodes from starting the same occurrence twice. After
downtime, each overdue schedule starts once.

The scheduler starts every registered schedule, including those for queues that
no running node consumes. Those runs wait in their queue, as they do with
`pg_cron`.

Choose the scheduler in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.PgFlow, cron_backend: :auto
```

| `cron_backend` | Effect |
| --- | --- |
| `:auto` (default) | `pg_cron` where it is usable, otherwise Elixir |
| `:elixir` | Always the Elixir scheduler |
| `:pg_cron` | Never the Elixir scheduler |
| `:disabled` | No Elixir scheduler. Development and test use this. |

None of these stop entries already in `pg_cron`. To run the Elixir schedules in
development, set `cron_backend: :auto` in `config/user_app.dev.exs`, which loads
after `config/dev.exs`.

**Switching schedulers does not move schedules.** If you enable `pg_cron` on a
database that used the Elixir scheduler, its schedules stop, and PgFlow logs a
warning that names them. For each one, run this in `psql` as the role the
application uses, then restart the workers:

```sql
SELECT pgflow.unschedule_cron('notification_sweep');
SELECT pgflow.schedule_cron('notification_sweep', '* * * * *');
```

List the Elixir schedules with their next and last runs:

```sql
SELECT flow_slug, cron_expression, active, next_run_at, last_run_at
FROM pgflow.cron_schedules ORDER BY flow_slug;
```

`pgflow_prune` runs daily at 05:05 and deletes finished runs older than seven
days for the queues listed under `config :goodbase, :extra_pgflow_prune`. Each
app has its own key, and runs of unlisted queues are kept.

## Discover a process across two connected VMs

This separate exercise uses the same exports and database without the `:media`
app. Both VMs select `none`. Discovery accepts explicit advertisements even for an
unselected service, and never expands an app key into its named workloads.

Save this example as `audio.exs` in `app/` for the exercise. The process that
accepts requests registers itself once ready. A supervisor registering on its
behalf would advertise the supervisor's PID instead.

```elixir
defmodule Media.Audio do
  use GenServer
  alias GoodBase.Workloads, as: W

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(_) do
    :ok = W.register(:media, :audio)
    {:ok, :ready}
  end

  @impl true
  def handle_call(:drain, _from, _) do
    :ok = W.unregister(:media, :audio)
    {:reply, :ok, :draining}
  end

  def handle_call(:work, _from, :draining), do: {:reply, {:error, :draining}, :draining}
  def handle_call(:work, _from, :ready), do: {:reply, :accepted, :ready}
end
```

Use a trusted local machine and the same OS user so both VMs share the Erlang
cookie. Start the provider in terminal one:

```sh
GOODBASE_WORKLOADS=none elixir --name audio@127.0.0.1 -S mix run --no-halt -r audio.exs -e '
  {:ok, _} = Media.Audio.start_link([])
  IO.puts(:ready)
'
```

After `ready` prints, run the observer once in terminal two. Subscribe before
connecting so the first remote PID arrives in a `:join` event.

```sh
GOODBASE_WORKLOADS=none elixir --name observer@127.0.0.1 -S mix run -e '
  alias GoodBase.Workloads, as: W
  {ref, []} = W.subscribe(:media, :audio)
  peer = :"audio@127.0.0.1"
  true = Node.connect(peer)
  pid = receive do
    {^ref, :join, {:media, :audio}, [pid]} -> pid
  after
    5000 -> raise "no provider joined"
  end
  false = W.registered?(:media, :audio)
  true = W.available?(:media, :audio)
  [^peer] = W.nodes(:media, :audio)
  :accepted = GenServer.call(pid, :work)
  :ok = GenServer.call(pid, :drain)
  receive do
    {^ref, :leave, {:media, :audio}, [^pid]} -> :ok
  after
    5000 -> raise "no withdrawal observed"
  end
  [] = W.members(:media, :audio)
  {:error, :draining} = GenServer.call(pid, :work)
  :ok = W.unsubscribe(ref)
  IO.puts("Joined, accepted, withdrew, rejected stale call")
'
```

Withdrawal cannot revoke a cached PID. Even after the observer receives the
`:leave` event, its cached PID still reaches the live server. The server
serializes withdrawal and the transition to `:draining` in one callback, so the
next request hits the rejection clause. Without that admission check, the server
could accept work while draining. Finish already admitted work before stopping.
Process exit removes membership, so a replacement process must register again. A
disconnected peer may still be running.

For a single key, initialize state from the returned PID list. Calling
`GoodBase.Workloads.subscribe()` with no arguments returns `{ref, snapshot}` with
a map of keys to PID lists. Apply every PID in each
`{ref, :join | :leave, key, pids}` batch. Count PIDs separately from distinct
nodes. `registered?` checks local membership, while `available?` includes visible
peers. Call `unsubscribe/1` in the subscribing process, and request a fresh
snapshot when restarting that process.

Stop the provider, remove the demo `audio.exs` file, and drop only the disposable
database by running `mix ecto.drop` with the original exports after confirming the
database name.

## Recover after discovery restarts

A peer reconnect restores remote advertisements. Restarting the local
`GoodBase.Workloads.Discovery` scope loses local registrations and subscriptions.
The admin cluster page subscribes again automatically. Other subscribers must
resubscribe and replace their old snapshot.

A missing provider can still accept work. Have each ready local owner call
`GoodBase.Workloads.register` again from its own process, and leave draining
owners withdrawn. For an advertised worker pool, such as a pool managed by the
standalone `agoodway/goodbase-plugin-flame` plugin, pause submissions, let
admitted work finish, and restart the host if the provider is missing. Check
`/admin/cluster` on a peer for the expected provider count before resuming
submissions.
