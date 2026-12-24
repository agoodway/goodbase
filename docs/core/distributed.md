# Distributed processes and rate limiting

## Distributed processes (Horde)

`GoodBase.Horde` starts a shared `GoodBase.Horde.Registry`, `GoodBase.Horde.DynamicSupervisor`, and `GoodBase.Horde.ClusterMonitor` under `GoodBase.Horde.Supervisor`. Both the registry and the dynamic supervisor use `members: :auto`, so visible BEAM nodes connected through `DNSCluster` join and leave the Horde cluster on their own.

### Generating a worker in your user app

Run `mix goodbase.gen.horde_worker` to generate a keyed worker or cluster singleton, along with its ExUnit test, inside your user app under `apps/`:

```bash
mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app
mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app --durex
mix goodbase.gen.horde_worker MyApp.Reconciler --app my_app --singleton
```

The generator rejects all upstream apps: `goodbase`, `goodbase_web`, `goodbase_issues`, `goodbase_runtime`, `goodbase_support`, `goodbase_analytics`, `goodbase_webhooks`, `goodbase_realtime`, `goodbase_search`, `goodbase_cdc`, and `goodbase_payments`. After writing the files, it prints the `:allowed_modules` and singleton startup snippets. Reference implementations live in `apps/goodbase/test/support/user_app/session_worker.ex` and `apps/goodbase/test/support/user_app/reconciler.ex`.

### Running a distributed worker or cluster singleton

Prefix registry keys with a domain tag so subsystems do not collide, and start or locate processes through `GoodBase.Horde`:

```elixir
defmodule MyApp.SessionWorker do
  use GenServer

  def via(session_id), do: GoodBase.Horde.via({:session_worker, session_id})

  def start_link(session_id) do
    GenServer.start_link(__MODULE__, session_id, name: via(session_id))
  end

  def ensure_started(session_id) do
    child_spec = Supervisor.child_spec({__MODULE__, session_id}, id: {:session_worker, session_id})
    GoodBase.Horde.ensure_started({:session_worker, session_id}, child_spec)
  end

  @impl true
  def init(session_id), do: {:ok, %{session_id: session_id}}
end
```

`GoodBase.Horde.whereis/1` returns the registered `pid` or `nil`, and `GoodBase.Horde.lookup/1` returns `[{pid, value}]`. The functions `start_child/1`, `terminate_child/1`, `which_children/0`, and `count_children/0` wrap the dynamic supervisor.

### Locking down modules and cluster nodes

Restrict which modules may run under `GoodBase.Horde.DynamicSupervisor` in `config/user_app.exs`. An empty list permits any module. Override `:allowed_modules` with `[]` in `config/user_app.test.exs` if your tests spawn ad-hoc processes.

```elixir
config :goodbase, GoodBase.Horde,
  allowed_modules: [MyApp.SessionWorker, MyApp.Reconciler]
```

To reject unexpected BEAM nodes in addition to your Erlang cookie and private network, set `CLUSTER_TRUSTED_SUFFIXES`, or `trusted_suffixes:` in config, to comma-separated node name suffixes such as `.internal,.fly.dev`. `GoodBase.Horde.ClusterMonitor` logs and disconnects nodes that do not match. It also emits `[:goodbase, :horde, :node, :up]`, `[:goodbase, :horde, :node, :rejected]`, and `[:goodbase, :horde, :node, :down]` telemetry events. Call `GoodBase.DebugLog.register(capture: GoodBase.Horde.node_events())` to capture them in the debug log.

In production, `DNS_CLUSTER_QUERY` accepts a single DNS query like `myapp.internal` or comma-separated entries with optional `basename=` prefixes like `web=web.internal,worker=worker.internal`.

Pass extra Horde options with `registry_options:` or `supervisor_options:`, or turn the Horde supervision tree off with `config :goodbase, GoodBase.Horde, enabled: false`.

## Checkpointing GenServer state (Durex)

`GoodBase.Durex` integrates [Durex](https://github.com/agoodway/durex) so any GenServer, including `GoodBase.Horde` workers, can checkpoint and restore its state across crashes or node migrations.

Goodbase configures Durex with `Durex.Store.Postgres` on `GoodBase.Repo`, storing checkpoints in the `durex.checkpoints` table under the `durex` schema. An hourly PgFlow maintenance job, `GoodBase.Durex.PruneExpiredJob`, deletes expired rows.

### Adding checkpointing to a GenServer

Pass `GoodBase.Durex.Store` as the `:store` option so your worker uses the configured backend and respects the `:enabled` switch. You can also pass `Durex.Store.Postgres`, `Durex.Store.Redis`, `Durex.Store.Tigris`, or a custom `Durex.Store` module directly. Place `use Durex` before any catch-all `handle_info/2` clause:

```elixir
defmodule MyApp.SessionWorker do
  use GenServer

  use Durex,
    store: GoodBase.Durex.Store,
    interval: 30_000,
    ttl: 300,
    version: 1

  @impl true
  def init(id) do
    Process.flag(:trap_exit, true)
    state = Durex.start_sync(__MODULE__, %{id: id, data: %{}})

    case Durex.maybe_restore(__MODULE__, state) do
      {:ok, nil} -> {:ok, state}
      {:ok, restored} -> {:ok, Map.merge(state, restored)}
    end
  end

  @impl true
  def terminate(_reason, state) do
    Durex.checkpoint(__MODULE__, state)
  end

  @impl Durex
  def serialize(state), do: Map.take(state, [:data])

  @impl Durex
  def deserialize(data), do: %{data: Map.get(data, "data", %{})}

  @impl Durex
  def checkpoint_key(%{id: id}), do: to_string(id)
end
```

You can generate a Horde worker with Durex enabled by running `mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app --durex`. That flag also works with `--singleton`.

### Configuring the store and namespace

In `config/user_app.exs`, set your product's `:app_name` as the checkpoint key prefix. You can also swap the backing store or turn checkpointing off:

```elixir
config :durex, :app_name, :my_app

# Optional: switch GoodBase.Durex.Store to Redis, Tigris, or a custom Durex.Store
# config :goodbase, GoodBase.Durex, store: Durex.Store.Redis
# config :durex, Durex.Store.Redis, connection: MyApp.Redis

# Optional: disable checkpointing through GoodBase.Durex.Store (or set DUREX_ENABLED=false)
# config :goodbase, GoodBase.Durex, enabled: false
```

Call `GoodBase.DebugLog.register(capture: GoodBase.Durex.events())` to capture `[:durex, :checkpoint, ...]` and `[:durex, :restore, ...]` telemetry events in the debug log. In tests that spawn PostgreSQL-backed Durex workers, `use GoodBase.DataCase, async: false` so spawned GenServers share the Ecto SQL sandbox.

## Rate limiting

`GoodBase.RateLimit` wraps [Hammer](https://github.com/ExHammer/hammer) with an ETS fixed-window store, `GoodBase.RateLimit.Store`, that synchronizes across clustered nodes over `GoodBase.PubSub`. When a node allows a hit, it broadcasts the increment to sibling nodes. Denied hits do not broadcast, so a flood does not amplify cluster traffic.

Upstream enforces 14 named buckets:

* `:login_ip` and `:login_email` limit password and magic-link login attempts.
* `:magic_link_ip` and `:magic_link_email` limit magic-link email requests.
* `:registration_ip` and `:registration_email` limit account registrations.
* `:password_reset_ip` and `:password_reset_email` limit password reset emails.
* `:confirmation_ip` and `:confirmation_email` limit email confirmation resends.
* `:api` limits authenticated `/api/v1` requests per user and OAuth client, per service account across all its credentials, or per admin API key.
* `:oauth_token` limits OAuth token, revoke, and introspect requests per IP.
* `:oauth_token_client` limits OAuth token requests for a single service account OAuth client.
* `:mcp` limits authenticated MCP requests per member.

The `:oauth_token_client` bucket counts twice. First it counts by client ID and IP before verifying the secret, and then it counts by client ID alone after verification succeeds. Because of that two-step check, a caller who knows only a client ID cannot exhaust that client's quota. OAuth Dynamic Client Registration keeps a separate Postgres-backed limiter in `GoodBase.Oauth.RateLimit` so client-creation counts survive restarts and stay strict across nodes.

Superadmins can toggle rate limiting and change any bucket's limit or window length live at `/admin/settings` through `GoodBase.Settings.Sources.RateLimit`. Setting a bucket's limit to `0` disables that bucket. Set `RATE_LIMIT_ENABLED` in the environment to lock the master toggle, or configure defaults and custom buckets in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.RateLimit,
  buckets: [
    api: [window_seconds: 60, limit: 300],
    login_email: false,
    exports: [window_seconds: 60, limit: 5]
  ]
```

Use `GoodBaseWeb.Plugs.RateLimit` in a controller or router for HTTP endpoints, or call `GoodBase.RateLimit.check/3` and `GoodBase.RateLimit.check_all/2` in LiveViews and context code:

```elixir
plug GoodBaseWeb.Plugs.RateLimit,
  bucket: :exports,
  by: :account,
  format: :json
```

Denials emit `[:goodbase, :rate_limit, :denied]` telemetry, counted by `GoodBaseWeb.Telemetry`, and set the HTTP `retry-after` header in whole seconds. To switch to another Hammer backend such as `Hammer.Redis`, set `config :goodbase, GoodBase.RateLimit, backend: MyApp.RateLimit` in `config/user_app.exs` and start that module in your own supervision tree.

