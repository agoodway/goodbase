defmodule GoodBase.Runtime.Production.Release do
  @moduledoc """
  Starts one linked production generation. Publish the read service only after
  all bindings and initial heartbeats succeed. An unavailable store or a lost
  required service shuts down this generation without restarting the umbrella.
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
    Fields,
    EventBuffer,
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

  @impl true
  def init([]) do
    Process.flag(:trap_exit, true)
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
      Enum.each(state.leases, fn {id, lease} -> :ok = Reads.heartbeat(state.reads, id, lease) end)
      schedule()
      Admission.init()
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
    {:ok, buffer} = EventBuffer.start_link(common)
    bindings = bind(policy, pin, buffer)
    leases = Map.new(bindings, fn {id, {lease, _}} -> {id, lease} end)
    links = links(policy, pin, leases)

    shared =
      common ++ [buffer: buffer, release_id: opts[:release_id], cursor_key: opts[:cursor_key]]

    {:ok, service} = IncidentService.start_link(shared ++ [leases: leases, links: links])

    {:ok, _} =
      Collector.start_link(
        common ++ [bindings: bindings, on_shed: fn -> IncidentService.shed(service) end]
      )

    {:ok, reads} =
      Reads.start_link(
        shared ++
          [
            transport: opts[:transport],
            incidents: &IncidentService.read(service, &1, &2),
            rule_enabled?: fn id, rule ->
              Lease.valid?(leases[id], pin, id) and mapped?(policy, pin, id, rule)
            end,
            sink_available?: fn id -> available?(links, pin.deployment, id) end
          ]
      )

    %{leases: leases, reads: reads}
  end

  defp bind(policy, pin, buffer) do
    sources = %{pin: fn -> Storage.pin(pin.deployment) end, ledger_ready: &Audit.ready/0}

    Map.new(Policy.account_ids(policy), fn id ->
      {:ok, account} = Policy.account(policy, pin, id)
      {:ok, lease} = Lease.start_link(policy: policy, account_id: id, sources: sources)
      {:ok, binding} = EventBuffer.bind(buffer, id, lease, Map.get(account, :aliases, %{}))
      {id, {lease, binding}}
    end)
  end

  defp links(policy, pin, leases) do
    sinks = Application.get_env(:goodbase_runtime, :extra_runtime_incident_sinks, [])

    if sinks[:local] && Enum.any?(Map.keys(leases), &requested?(policy, pin, &1)) do
      {:ok, _} = Links.start_link(policy: policy, leases: leases, sink: sinks[:local])
      Links
    end
  end

  defp requested?(policy, pin, id) do
    {:ok, account} = Policy.account(policy, pin, id)
    Enum.any?(account.rules, &(&1.link != :off))
  end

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
    Enum.each(state.leases, fn {id, lease} ->
      case Reads.heartbeat(state.reads, id, lease) do
        :ok -> :ok
        {:error, :forbidden} -> Process.exit(lease, :shutdown)
        {:error, :store_unavailable} -> Logger.warning("Runtime registration unavailable")
      end
    end)

    schedule()
    {:noreply, state}
  end

  def handle_info({:EXIT, pid, _}, state) do
    live = Map.reject(state.leases, fn {_, lease} -> lease == pid end)

    if live == state.leases or map_size(live) == 0,
      do: unavailable(),
      else: {:noreply, %{state | leases: live}}
  end

  @impl true
  def format_status(status), do: Map.new(status, fn {k, _} -> {k, :redacted} end)

  defp unavailable do
    Logger.warning("GoodBase Runtime production profile unavailable")
    {:stop, :shutdown, %{}}
  end
end
