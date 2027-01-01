defmodule GoodBase.Runtime.Production.Release do
  @moduledoc """
  Starts one linked production generation. Publish the read service only after
  the lease, the collector and the first heartbeat succeed. An unavailable store or a lost
  required service shuts down this generation without restarting the umbrella.

  Boot parses the policy once. `active/0` returns it to pages that need the
  captured units and limits, until this generation stops. It decides nothing
  about access: every read still checks the lease, the pin and the reader.
  """
  use GenServer, restart: :temporary
  require Logger

  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production
  alias GoodBase.Runtime.Production.Access.Lease

  alias GoodBase.Runtime.Production.{
    Audit,
    Collector,
    Directory,
    EventBuffer,
    Fields,
    IncidentService,
    Links,
    Policy,
    Reads
  }

  alias GoodBase.Runtime.Production.Audit.Admission
  alias GoodBase.Runtime.Production.Directory.Storage

  @doc "Boot asynchronously so a slow policy or audit store cannot delay the host application."
  @spec start_link([]) :: GenServer.on_start()
  def start_link([]), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc """
  The policy this node booted with, with its captured units and limits, or
  `:error` while no generation is running. Changing the configuration after
  boot changes nothing here until the next boot.
  """
  @spec active() :: {:ok, Policy.t()} | :error
  def active do
    case :ets.lookup(__MODULE__, :policy) do
      [{:policy, policy}] -> {:ok, policy}
      [] -> :error
    end
  rescue
    # The table goes with the generation that owned it.
    ArgumentError -> :error
  end

  @impl true
  def init([]) do
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, %{}, {:continue, :boot}}
  end

  @impl true
  def handle_continue(:boot, _) do
    with {:ok, policy} <- Policy.parse(Application.get_env(:goodbase_runtime, Production)),
         {:ok, opts} <- options(),
         pin = Policy.pin(policy),
         ^pin <- Storage.pin(pin.deployment),
         :ok <- Audit.ready() do
      state = start(policy, pin, opts)
      :ok = Reads.heartbeat(state.reads, state.lease)
      schedule()
      Admission.init()
      true = :ets.insert(__MODULE__, {:policy, policy})
      true = Process.register(state.reads, Reads)
      {:noreply, state}
    else
      _ -> unavailable()
    end
  catch
    _, _ -> unavailable()
  end

  defp options do
    opts = Application.get_env(:goodbase_runtime, __MODULE__, [])

    with true <- Keyword.keyword?(opts),
         {:ok, opts} <-
           Keyword.validate(opts, [:trusted_tls, :release_id, :cursor_key, :transport]),
         true <- opts[:trusted_tls] === true and Fields.label?(opts[:release_id]),
         <<_::256>> <- opts[:cursor_key] do
      {:ok, opts}
    else
      _ -> :error
    end
  end

  defp start(policy, pin, opts) do
    common = [policy: policy, runtime_id: Context.id("ri_")]
    sources = %{pin: fn -> Storage.pin(pin.deployment) end, ledger_ready: &Audit.ready/0}
    {:ok, lease} = Lease.start_link(policy: policy, sources: sources)
    {:ok, buffer} = EventBuffer.start_link(common ++ [lease: lease])
    links = links(policy, lease)

    shared =
      common ++ [buffer: buffer, release_id: opts[:release_id], cursor_key: opts[:cursor_key]]

    {:ok, service} = IncidentService.start_link(shared ++ [lease: lease, links: links])

    {:ok, _} =
      Collector.start_link(
        common ++ [buffer: buffer, on_shed: fn -> IncidentService.shed(service) end]
      )

    {:ok, reads} =
      Reads.start_link(
        shared ++
          [
            transport: opts[:transport],
            incidents: &IncidentService.read(service, &1, &2),
            rule_enabled?: fn id, rule ->
              Lease.valid?(lease, pin, id) and mapped?(policy, pin, id, rule)
            end,
            sink_available?: fn id -> available?(links, pin.deployment, id) end
          ]
      )

    %{lease: lease, reads: reads}
  end

  defp links(policy, lease) do
    sinks = Application.get_env(:goodbase_runtime, :extra_runtime_incident_sinks, [])

    if sinks[:local] && Enum.any?(Policy.settings(policy), &requested?/1) do
      {:ok, _} = Links.start_link(policy: policy, lease: lease, sink: sinks[:local])
      Links
    end
  end

  defp requested?({_, %{rules: rules}}), do: Enum.any?(rules, &(&1.link != :off))

  defp available?(nil, _, _), do: false

  defp available?(Links, deployment, id) do
    match?([_ | _], Links.capabilities(%{deployment: deployment, account_id: id}))
  end

  defp mapped?(policy, pin, id, name) do
    {:ok, account} = Policy.account(policy, pin, id)
    actions = Map.values(Map.get(account, :aliases, %{}))

    Enum.any?(account.rules, fn rule ->
      rule.id == name and (not Map.has_key?(rule, :action) or rule.action in actions)
    end)
  end

  defp schedule, do: Process.send_after(self(), :heartbeat, Directory.heartbeat_ms())

  @impl true
  def handle_info(:heartbeat, state) do
    case Reads.heartbeat(state.reads, state.lease) do
      :ok -> :ok
      {:error, :forbidden} -> Process.exit(state.lease, :shutdown)
      {:error, :store_unavailable} -> Logger.warning("Runtime registration unavailable")
    end

    schedule()
    {:noreply, state}
  end

  def handle_info({:EXIT, _, _}, _), do: unavailable()

  @impl true
  def format_status(status), do: Map.new(status, fn {k, _} -> {k, :redacted} end)

  defp unavailable do
    Logger.warning("GoodBase Runtime production profile unavailable")
    {:stop, :shutdown, %{}}
  end
end
