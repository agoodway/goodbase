# Distributed processes and rate limiting

## Distributed processes (Horde)

`GoodBase.Horde` starts a shared `GoodBase.Horde.Registry`,
`GoodBase.Horde.DynamicSupervisor`, and `GoodBase.Horde.ClusterMonitor` under
`GoodBase.Horde.Supervisor`. Both the registry and dynamic supervisor use
`members: :auto`, so visible BEAM nodes connected through `DNSCluster` join
and leave the Horde cluster automatically.

### Generating a worker in your user app

Use `mix goodbase.gen.horde_worker` to scaffold a keyed worker or cluster
singleton (plus its ExUnit test) inside your user app under `apps/`:

```bash
mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app
mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app --durex
mix goodbase.gen.horde_worker MyApp.Reconciler --app my_app --singleton
```

The generator refuses upstream apps (`goodbase`, `goodbase_web`,
`goodbase_webhooks`, `goodbase_issues`) and prints the
`:allowed_modules` and singleton bootstrap snippets. Reference implementations live in
`apps/goodbase/test/support/user_app/session_worker.ex` and `reconciler.ex`.

### Running a distributed worker or cluster singleton

Prefix registry keys with a domain tag so subsystems do not collide, and start
or locate processes through `GoodBase.Horde`:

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

`GoodBase.Horde.whereis/1` returns the registered `pid` or `nil`, `lookup/1`
returns `[{pid, value}]`, and `start_child/1`, `terminate_child/1`,
`which_children/0`, and `count_children/0` wrap the dynamic supervisor.

### Locking down modules and cluster nodes

Restrict which modules may run under `GoodBase.Horde.DynamicSupervisor` in
`config/user_app.exs` (an empty list permits any module; override with `[]` in
`config/test.exs` if tests spawn ad-hoc processes):

```elixir
config :goodbase, GoodBase.Horde,
  allowed_modules: [MyApp.SessionWorker, MyApp.Reconciler]
```

To reject unexpected BEAM nodes as defense in depth alongside your Erlang
cookie and private network, set `CLUSTER_TRUSTED_SUFFIXES` (or
`trusted_suffixes:` in config) to comma-separated node name suffixes such as
`.internal,.fly.dev`. `GoodBase.Horde.ClusterMonitor` logs and disconnects nodes
that do not match, and emits `[:goodbase, :horde, :node, :up | :rejected | :down]`
telemetry events (pass `GoodBase.Horde.node_events()` to
`GoodBase.DebugLog.register/1` to capture them in the debug log).

In production, `DNS_CLUSTER_QUERY` accepts a single DNS query (`myapp.internal`)
or comma-separated entries with optional `basename=` prefixes
(`web=web.internal,worker=worker.internal`).

Pass extra Horde options with `registry_options:` or `supervisor_options:`, or
turn the subtree off with `config :goodbase, GoodBase.Horde, enabled: false`.

## Checkpointing GenServer state (Durex)

`GoodBase.Durex` integrates [Durex](https://github.com/agoodway/durex) so any
GenServer (including `GoodBase.Horde` workers) can checkpoint and restore its
state across crashes or node migrations.

Goodbase ships Durex preconfigured with `Durex.Store.Postgres` on
`GoodBase.Repo` (schema `durex`, table `durex.checkpoints`), plus an hourly
PgFlow maintenance job (`GoodBase.Durex.PruneExpiredJob`) that deletes expired
rows.

### Adding checkpointing to a GenServer

Use `GoodBase.Durex.Store` as the `:store` option so your worker inherits the
configured backend and `:enabled` switch (or pass `Durex.Store.Postgres`,
`Durex.Store.Redis`, `Durex.Store.Tigris`, or a custom `Durex.Store` directly).
Place `use Durex` before any catch-all `handle_info/2` clause:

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

You can also scaffold a Durex-wired Horde worker directly with
`mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app --durex` (works
with `--singleton` as well).

### Configuring the store and namespace

In `config/user_app.exs`, set your product's `:app_name` (used as the key
prefix) and optionally swap the backing store or turn checkpointing off:

```elixir
config :durex, :app_name, :my_app

# Optional: switch GoodBase.Durex.Store to Redis, Tigris, or a custom Durex.Store
# config :goodbase, GoodBase.Durex, store: Durex.Store.Redis
# config :durex, Durex.Store.Redis, connection: MyApp.Redis

# Optional: disable checkpointing through GoodBase.Durex.Store (or set DUREX_ENABLED=false)
# config :goodbase, GoodBase.Durex, enabled: false
```

Pass `GoodBase.Durex.events()` to `GoodBase.DebugLog.register(capture: ...)` to
capture `[:durex, :checkpoint, ...]` and `[:durex, :restore, ...]` telemetry
events in the debug log. In tests that spawn PostgreSQL-backed Durex workers,
`use GoodBase.DataCase, async: false` so spawned GenServers share the Ecto SQL
sandbox automatically.

## Rate limiting

`GoodBase.RateLimit` wraps [Hammer](https://github.com/ExHammer/hammer) with an
ETS fixed-window store synchronized across clustered nodes over
`GoodBase.PubSub`. Allowed hits broadcast their increment to sibling nodes;
denied hits do not, so a flood does not amplify cluster traffic.

Upstream enforces named buckets on password and magic-link logins (`:login_ip`,
`:login_email`), magic-link emails (`:magic_link_ip`, `:magic_link_email`),
registration (`:registration_ip`, `:registration_email`), authenticated
`/api/v1` requests (`:api`, keyed by person and OAuth client, by service account
across all its credentials, or by admin key), OAuth token/revoke/introspect
endpoints (`:oauth_token`, by IP), token requests of one service account OAuth
client (`:oauth_token_client`), and MCP endpoints (`:mcp`). `:oauth_token_client`
counts twice: by client ID and IP before the secret is checked, then by client ID
alone once it is verified. So someone who knows only a client ID cannot use up
that client's limit. OAuth Dynamic Client
Registration keeps its Postgres-backed limiter in `GoodBase.Oauth.RateLimit` so
client-creation counts survive restarts and stay strict across nodes.

Superadmins can toggle rate limiting and change any upstream bucket's limit or
window length live at `/admin/settings` (`GoodBase.Settings.Sources.RateLimit`,
setting a limit to `0` disables that bucket). You can also set defaults in
`config/config.exs` without editing upstream code (and set `RATE_LIMIT_ENABLED`
to lock the master toggle in the environment):

```elixir
config :goodbase, GoodBase.RateLimit,
  buckets: [
    api: [window_seconds: 60, limit: 300],
    login_email: false,
    exports: [window_seconds: 60, limit: 5]
  ]
```

Use `GoodBaseWeb.Plugs.RateLimit` in a controller or router for HTTP endpoints,
or `GoodBase.RateLimit.check/3` and `check_all/2` in LiveViews and context code:

```elixir
plug GoodBaseWeb.Plugs.RateLimit,
  bucket: :exports,
  by: :account,
  format: :json
```

Denials emit `[:goodbase, :rate_limit, :denied]` telemetry (counted by
`GoodBaseWeb.Telemetry`) and set HTTP `retry-after` in whole seconds. To switch
to another Hammer backend such as `Hammer.Redis`, set
`config :goodbase, GoodBase.RateLimit, backend: MyApp.RateLimit` and start that
module in your own supervision tree.

