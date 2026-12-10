defmodule GoodBase.Issues.CloudIPBlocker do
  @moduledoc """
  Cluster-aware coordinator that elects a single `:global` leader to fetch cloud
  provider CIDR snapshots from GoodIssues Cloud, compile them into an `Iptrie`,
  and distribute the trie across connected BEAM nodes.

  Disabled by default. Enable under `:goodbase_issues, :cloud_ip_blocker` with
  GoodIssues Cloud credentials configured, and mount
  `GoodBase.IssuesWeb.Plugs.CloudIPBlocker` in `:pre_parser_plugs`.
  """

  use GenServer

  require Logger

  alias GoodBase.Issues.CloudIPBlocker.{Distributor, Fetcher, Store}
  alias GoodBase.Issues.Config, as: IssuesConfig

  @default_fetch_interval_ms :timer.hours(6)
  @default_retry_base_ms 30_000
  @default_retry_max_ms :timer.minutes(15)
  @max_retry_count 20

  @type t :: %__MODULE__{}

  defstruct [
    :leader_ref,
    :timer_ref,
    :snapshot_id,
    :last_fetched_at,
    :last_error,
    :fetch_interval_ms,
    :retry_base_ms,
    :retry_max_ms,
    :push_fun,
    role: :standby,
    range_count: 0,
    retry_count: 0,
    enabled: true,
    failed_nodes: []
  ]

  @doc "Starts the CloudIPBlocker coordinator."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Triggers an immediate snapshot fetch on the active cluster leader."
  @spec fetch_now() :: {:ok, map()} | {:error, term()}
  def fetch_now do
    case :global.whereis_name(__MODULE__) do
      :undefined -> {:error, :no_leader}
      pid -> GenServer.call(pid, :fetch_now, 60_000)
    end
  end

  @doc "Returns the status map of this node's CloudIPBlocker process."
  @spec status() :: {:ok, map()} | {:error, :not_running}
  def status do
    GenServer.call(__MODULE__, :status)
  catch
    :exit, {:noproc, _details} -> {:error, :not_running}
  end

  @impl true
  def init(opts) do
    enabled = Keyword.get(opts, :enabled, true)

    unless enabled do
      Store.clear()
    end

    state = %__MODULE__{
      role: :standby,
      fetch_interval_ms: Keyword.get(opts, :fetch_interval_ms, @default_fetch_interval_ms),
      retry_base_ms: Keyword.get(opts, :retry_base_ms, @default_retry_base_ms),
      retry_max_ms: Keyword.get(opts, :retry_max_ms, @default_retry_max_ms),
      push_fun: Keyword.get(opts, :push_fun, &Distributor.push_to_node/2),
      retry_count: 0,
      range_count: 0,
      enabled: enabled
    }

    if enabled do
      {:ok, try_become_leader(state)}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_call(:fetch_now, _from, %{role: :leader} = state) do
    case do_fetch(state) do
      {:ok, result, new_state} -> {:reply, {:ok, result}, new_state}
      {:error, reason, new_state} -> {:reply, {:error, reason}, new_state}
    end
  end

  def handle_call(:fetch_now, _from, state) do
    {:reply, {:error, :not_leader}, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    status = %{
      snapshot_id: state.snapshot_id,
      range_count: state.range_count,
      last_fetched_at: state.last_fetched_at,
      role: state.role,
      last_error: state.last_error
    }

    {:reply, {:ok, status}, state}
  end

  @impl true
  def handle_cast({:sync_node, target_node}, %{role: :leader} = state) do
    push_current_trie(target_node, state)
    {:noreply, state}
  end

  def handle_cast({:sync_node, _target_node}, state), do: {:noreply, state}

  @impl true
  def handle_info(:fetch, %{role: :leader} = state) do
    case do_fetch(state) do
      {:ok, _result, new_state} ->
        {:noreply, schedule_fetch(new_state, new_state.fetch_interval_ms)}

      {:error, _reason, new_state} ->
        {:noreply, schedule_retry(new_state)}
    end
  end

  def handle_info(:fetch, state), do: {:noreply, state}

  @impl true
  def handle_info({:nodeup, target_node}, %{role: :leader} = state) do
    push_current_trie(target_node, state)
    {:noreply, state}
  end

  def handle_info({:nodeup, _target_node}, state), do: {:noreply, state}

  def handle_info({:nodedown, _target_node}, state), do: {:noreply, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{leader_ref: ref} = state) do
    Logger.info("GoodBase.Issues.CloudIPBlocker: Leader went down, attempting to become leader")
    {:noreply, try_become_leader(%{state | role: :standby, leader_ref: nil})}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def handle_info(msg, state) do
    Logger.debug("GoodBase.Issues.CloudIPBlocker: Unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  defp try_become_leader(state) do
    case :global.register_name(__MODULE__, self()) do
      :yes ->
        Logger.info("GoodBase.Issues.CloudIPBlocker: Became leader on #{node()}")
        _ = :net_kernel.monitor_nodes(true)
        send(self(), :fetch)
        %{state | role: :leader}

      :no ->
        Logger.info("GoodBase.Issues.CloudIPBlocker: Entering standby on #{node()}")
        monitor_leader(state)
    end
  end

  defp monitor_leader(state) do
    case :global.whereis_name(__MODULE__) do
      :undefined ->
        try_become_leader(state)

      pid ->
        ref = Process.monitor(pid)
        GenServer.cast(pid, {:sync_node, node()})
        %{state | role: :standby, leader_ref: ref}
    end
  end

  defp push_current_trie(target_node, state) do
    with true <- target_node != node(),
         trie when not is_nil(trie) <- Store.get() do
      start_push_task(fn -> state.push_fun.(target_node, trie) end)
    end

    :ok
  end

  defp start_push_task(fun) do
    case Process.whereis(GoodBase.Issues.TaskSupervisor) do
      nil -> Task.start(fun)
      _pid -> Task.Supervisor.start_child(GoodBase.Issues.TaskSupervisor, fun)
    end
  end

  defp do_fetch(state) do
    case IssuesConfig.cloud_config() do
      {:ok, %{client: client}} ->
        fetch_and_distribute(client, state)

      :disabled ->
        reason = {:config_error, :cloud_disabled}
        Logger.warning("GoodBase.Issues.CloudIPBlocker: Cloud config unavailable")
        {:error, reason, %{state | last_error: reason}}
    end
  end

  defp fetch_and_distribute(client, state) do
    case Fetcher.fetch(client) do
      {:ok, %{snapshot_id: snapshot_id, cidr_blocks: cidr_blocks}} ->
        trie = Store.build_and_put(cidr_blocks)
        {nodes_updated, failed_nodes} = Distributor.broadcast(trie, push_fun: state.push_fun)
        range_count = length(cidr_blocks)

        result = %{
          range_count: range_count,
          snapshot_id: snapshot_id,
          nodes_updated: nodes_updated
        }

        Logger.info(
          "GoodBase.Issues.CloudIPBlocker: Fetched #{range_count} ranges (snapshot: #{snapshot_id}), distributed to #{nodes_updated} nodes"
        )

        new_state = %{
          state
          | snapshot_id: snapshot_id,
            range_count: range_count,
            last_fetched_at: DateTime.utc_now(),
            last_error: nil,
            retry_count: 0,
            failed_nodes: failed_nodes
        }

        {:ok, result, new_state}

      {:error, reason} ->
        Logger.warning("GoodBase.Issues.CloudIPBlocker: Fetch failed: #{inspect(reason)}")
        {:error, reason, %{state | last_error: reason}}
    end
  end

  defp schedule_fetch(state, interval_ms) do
    cancel_timer(state)
    ref = Process.send_after(self(), :fetch, interval_ms)
    %{state | timer_ref: ref}
  end

  defp schedule_retry(state) do
    capped_count = min(state.retry_count, @max_retry_count)
    delay = min(state.retry_base_ms * trunc(:math.pow(2, capped_count)), state.retry_max_ms)

    Logger.info(
      "GoodBase.Issues.CloudIPBlocker: Scheduling retry in #{delay}ms (attempt #{capped_count + 1})"
    )

    schedule_fetch(%{state | retry_count: capped_count + 1}, delay)
  end

  defp cancel_timer(%{timer_ref: nil}), do: :ok
  defp cancel_timer(%{timer_ref: ref}), do: Process.cancel_timer(ref)
end
