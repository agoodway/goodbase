defmodule GoodBase.TestPeer do
  @moduledoc """
  Runs named local BEAMs without distributing the ExUnit node. The control
  channel stays available during partitions. Peers start only `GoodBase.Repo`
  and its dependencies; use `call/4` to start the services under test.

  `with_peer/2` creates a fresh, unmigrated PostgreSQL database per peer.
  To share one disposable database, nest `with_peer/3` calls inside
  `with_database/1` and pass the same database to both.
  """

  alias Ecto.Adapters.Postgres
  alias ExUnit.Callbacks
  alias GoodBase.Repo

  @timeout 10_000

  @type t :: %{pid: pid(), node: node(), database: String.t()}

  @doc "Yields Repo options for a database dropped when the callback returns or raises."
  @spec with_database((keyword() -> result)) :: result when result: var
  def with_database(fun) do
    database = "goodbase_peer_" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)

    config =
      Repo.config()
      |> Keyword.take([:hostname, :port, :username, :password, :socket_dir, :socket, :ssl])
      |> Keyword.merge(database: database, pool_size: 2, log: false)

    :ok = Postgres.storage_up([{:timezone, nil} | config])
    drop = fn -> :ok = Postgres.storage_down([{:force_drop, true} | config]) end
    Callbacks.on_exit(database, drop)

    try do
      fun.(config)
    after
      drop.()
      Callbacks.on_exit(database, fn -> :ok end)
    end
  end

  @doc "Boots a peer with its own database and application environment, e.g. `[goodbase: [role: :worker]]`."
  @spec with_peer(keyword(), (t() -> result)) :: result when result: var
  def with_peer(env, fun), do: with_database(&with_peer(&1, env, fun))

  @doc "Boots a peer using the Repo options from `with_database/1`."
  @spec with_peer(keyword(), keyword(), (t() -> result)) :: result when result: var
  def with_peer(config, env, fun) do
    "goodbase_peer_" <> _ = database = Keyword.fetch!(config, :database)

    opts = %{
      name: :peer.random_name(~c"goodbase"),
      host: ~c"127.0.0.1",
      longnames: true,
      connection: :standard_io,
      args: [~c"+S", ~c"2", ~c"-kernel", ~c"inet_dist_use_interface", ~c"{127,0,0,1}"]
    }

    child = %{
      id: make_ref(),
      start: {:peer, :start_link, [opts]},
      restart: :temporary
    }

    {:ok, pid, name} = Callbacks.start_supervised(child)
    peer = %{pid: pid, node: name, database: database}

    try do
      :ok = call(peer, :code, :add_paths, [:code.get_path()])
      :ok = call(peer, __MODULE__, :boot, [config, env])
      fun.(peer)
    after
      ref = Process.monitor(pid)
      :peer.cast(pid, :erlang, :halt, [])

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        @timeout -> Callbacks.stop_supervised!(child.id)
      end
    end
  end

  @doc "Calls an MFA over the peer's standard I/O channel, independent of BEAM connectivity."
  @spec call(t(), module(), atom(), list()) :: term()
  def call(peer, module, function, args),
    do: :peer.call(peer.pid, module, function, args, @timeout)

  @doc "Establishes a distribution link between two peers."
  @spec connect(t(), t()) :: :ok
  def connect(left, right) do
    true = call(left, Node, :connect, [right.node])
    :ok
  end

  @doc "Disconnects the peers and waits for the remote node-down notification."
  @spec disconnect(t(), t()) :: :ok
  def disconnect(left, right), do: call(right, __MODULE__, :await_disconnect, [left.node])

  @doc "Peer-side entry point that installs the monitor before requesting the disconnect."
  @spec await_disconnect(node()) :: :ok
  def await_disconnect(other) do
    true = Node.monitor(other, true)
    :ok = :erpc.cast(other, Node, :disconnect, [node()])

    receive do
      {:nodedown, ^other} -> :ok
    after
      5000 -> raise "timed out disconnecting #{other}"
    end
  end

  @doc "Peer-side entry point that confirms the Repo can query the expected database."
  @spec boot(keyword(), keyword()) :: :ok
  def boot(config, env) do
    Application.put_all_env(env, persistent: true)
    Application.put_env(:goodbase, Repo, config, persistent: true)
    for app <- [:elixir, :ecto_sql, :postgrex], do: {:ok, _} = Application.ensure_all_started(app)
    {:ok, pid} = Repo.start_link()
    Process.unlink(pid)
    %{rows: [[database]]} = Repo.query!("SELECT current_database()")
    ^database = Keyword.fetch!(config, :database)
    :ok
  end
end
