defmodule GoodBase.CDC.Application do
  @moduledoc false
  @behaviour GoodBase.Workloads.Source

  @impl true
  def workloads, do: [:goodbase_cdc]
end

defmodule GoodBase.CDC.Supervisor do
  @moduledoc false
  use Supervisor
  alias GoodBase.CDC
  alias GoodBase.CDC.{Manifest, Poller, Reader}
  alias GoodBase.CDC.Triggers.Dispatch

  @doc "Starts the CDC owner with the node’s workload selection."
  def start_link(selected), do: Supervisor.start_link(__MODULE__, selected, name: __MODULE__)

  @impl true
  def init(selected) do
    opts = CDC.config()

    children =
      if selected and opts[:enabled] do
        Manifest.routes!(opts)
        reader = if Keyword.get(opts, :reader, true), do: [{Reader, []}], else: []
        triggers = Dispatch.children(opts)
        [{Poller, []}, {GoodBase.CDC.Monitor, []}] ++ triggers ++ reader
      else
        []
      end

    Supervisor.init(children, strategy: :one_for_one)
  end
end

defmodule GoodBase.CDC.Reader do
  @moduledoc false
  use GenServer
  import GoodBase.CDC
  alias GoodBase.CDC.{Capture, Manifest}
  require Logger

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)
  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    send(self(), :connect)
    {:ok, nil}
  end

  @doc "Checks the replication login and database identity before starting the reader."
  def connect!(opts) do
    conn =
      Keyword.take(opts[:connection], [:hostname, :port, :database, :username, :password, :ssl])

    verify_login!(conn)
    Manifest.register!(opts)
    start_replication(opts, conn)
  end

  @doc "Checks that the dedicated replication endpoint still matches the Repo."
  def verify_login!(conn) do
    :verify_peer = conn[:ssl][:verify]
    {:ok, pid} = Postgrex.start_link(conn)

    try do
      [[cluster, db]] =
        Postgrex.query!(
          pid,
          "SELECT system_identifier::text,current_database() FROM pg_control_system(),pg_roles WHERE rolname=current_user AND rolreplication AND NOT rolsuper",
          []
        ).rows

      [[^cluster, ^db]] =
        query("SELECT system_identifier::text,current_database() FROM pg_control_system()").rows
    after
      GenServer.stop(pid)
    end
  end

  @doc "Starts WalEx for an already validated connection and permanent slot."
  def start_replication(opts, conn) do
    snapshot = Keyword.put(opts, :connection, database: conn[:database])

    walex =
      conn ++
        [
          name: GoodBase.CDC,
          publication: opts[:publication],
          slot_name: opts[:slot_name],
          slot_policy: :existing_only,
          durable_slot: true,
          ack_after_processing: true,
          subscriptions: [:all_tables],
          modules: [Capture]
        ]

    Supervisor.start_link(
      [
        %{id: Capture, start: {Agent, :start_link, [fn -> snapshot end, [name: Capture]]}},
        {WalEx.Supervisor, walex}
      ],
      strategy: :rest_for_one,
      max_restarts: 0
    )
  end

  @impl true
  def handle_info(:connect, nil) do
    {:ok, pid} = connect!(config())
    {:noreply, pid}
  rescue
    _ -> wait()
  catch
    _, _ -> wait()
  end

  def handle_info({:EXIT, pid, _}, pid), do: wait()
  def handle_info(_, pid), do: {:noreply, pid}

  defp wait do
    Logger.error(
      "CDC reader unavailable. Check credentials, source registration, publication and slot"
    )

    signal(:reader_unavailable, %{count: 1})
    Process.send_after(self(), :connect, 5000)
    {:noreply, nil}
  end

  @impl true
  def terminate(_, pid) when is_pid(pid), do: Supervisor.stop(pid)
  def terminate(_, _), do: :ok
end

defmodule GoodBase.CDC.Poller do
  @moduledoc false
  use GenServer
  import GoodBase.CDC
  alias GoodBase.CDC.Dispatcher
  require Logger
  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, [])
  @impl true
  def init(_) do
    send(self(), :poll)
    send(self(), :purge)
    {:ok, nil}
  end

  @impl true
  def handle_info(:poll, state) do
    delay = if Dispatcher.once() == :complete, do: 0, else: 500
    Process.send_after(self(), :poll, delay)
    {:noreply, state}
  rescue
    _ ->
      Logger.error("CDC dispatch unavailable")
      Process.send_after(self(), :poll, 5000)
      {:noreply, state}
  end

  def handle_info(:purge, state) do
    result = Dispatcher.purge(Keyword.get(config(), :retention_hours, 24))
    Process.send_after(self(), :purge, if(result.num_rows == 1000, do: 0, else: 10_000))
    {:noreply, state}
  rescue
    _ ->
      Logger.error("CDC cleanup failed")
      Process.send_after(self(), :purge, 10_000)
      {:noreply, state}
  end
end

defmodule GoodBase.CDC.Monitor do
  alias GoodBase.CDC
  alias GoodBase.CDC.Health
  @moduledoc false
  use GenServer
  require Logger

  @doc "Samples WAL independently of destination processing."
  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil), do: {:ok, nil, 0}

  @impl true
  def handle_info(:timeout, state) do
    Process.send_after(self(), :timeout, 10_000)
    {:noreply, Health.sample(CDC.config(), state)}
  rescue
    _ ->
      Logger.error("CDC health check failed")
      {:noreply, state}
  end
end
