defmodule GoodBase.Issues.HeartbeatMonitor.Watcher do
  @moduledoc """
  Periodically runs a single configured heartbeat health check and sends success
  or failure pings to GoodIssues Cloud via `GoodissuesEx`.
  """

  use GenServer

  require Logger

  alias GoodBase.Issues.Config, as: IssuesConfig
  alias GoodBase.Issues.HeartbeatMonitor.{HealthCheck, Sanitize}

  @doc "Starts a watcher process for `monitor_config`."
  @spec start_link(map()) :: GenServer.on_start()
  def start_link(monitor_config) do
    GenServer.start_link(__MODULE__, monitor_config)
  end

  @impl true
  @spec init(map()) :: {:ok, map()} | :ignore
  def init(config) do
    case IssuesConfig.cloud_config() do
      {:ok, cloud_config} ->
        {:ok, _ref} = :timer.send_interval(config.interval_ms, :check)
        {:ok, %{config: config, cloud_config: cloud_config}}

      :disabled ->
        Logger.warning(
          "GoodBase.Issues.HeartbeatMonitor: Watcher #{config.name} cannot start, cloud config disabled"
        )

        :ignore
    end
  end

  @impl true
  def handle_info(:check, %{config: config} = state) do
    if IssuesConfig.cloud_enabled?() do
      Task.Supervisor.async_nolink(GoodBase.Issues.TaskSupervisor, fn ->
        HealthCheck.execute(config)
      end)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({ref, {:ok, :healthy}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    dispatch_ping(:success, state)
    {:noreply, state}
  end

  @impl true
  def handle_info({ref, {:error, failure}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    dispatch_ping(:failure, state, failure)
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    dispatch_ping(:failure, state, %{reason: "check_task_crashed"})
    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  defp dispatch_ping(type, state, failure \\ nil) do
    children = Task.Supervisor.children(GoodBase.Issues.TaskSupervisor)

    if length(children) >= IssuesConfig.cloud_max_in_flight() do
      Logger.warning(
        "GoodBase.Issues.HeartbeatMonitor: Too many in-flight tasks (#{length(children)}), dropping ping for #{state.config.name}"
      )
    else
      Task.Supervisor.start_child(GoodBase.Issues.TaskSupervisor, fn ->
        send_ping(type, state, failure)
      end)
    end
  end

  defp send_ping(:success, state, _failure) do
    payload = build_success_payload(state.config)

    case GoodissuesEx.ping_heartbeat_ping(
           state.cloud_config.client,
           state.cloud_config.project_id,
           state.config.heartbeat_token,
           payload
         ) do
      {:ok, _response} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "GoodBase.Issues.HeartbeatMonitor: ping failed for #{state.config.name}: #{Sanitize.sanitize(reason)}"
        )
    end
  end

  defp send_ping(:failure, state, failure) do
    payload = build_failure_payload(state.config, failure)

    case GoodissuesEx.fail_heartbeat_ping(
           state.cloud_config.client,
           state.cloud_config.project_id,
           state.config.heartbeat_token,
           payload
         ) do
      {:ok, _response} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "GoodBase.Issues.HeartbeatMonitor: fail ping failed for #{state.config.name}: #{Sanitize.sanitize(reason)}"
        )
    end
  end

  defp build_success_payload(config) do
    base = %{
      monitor_name: Sanitize.sanitize(config.name),
      node: to_string(node())
    }

    Map.merge(sanitize_metadata(config.metadata), base)
  end

  defp build_failure_payload(config, failure) do
    base = %{
      monitor_name: Sanitize.sanitize(config.name),
      node: to_string(node()),
      check: Sanitize.sanitize(config.check),
      failure: failure
    }

    Map.merge(sanitize_metadata(config.metadata), base)
  end

  defp sanitize_metadata(metadata) when is_map(metadata) do
    Map.new(metadata, fn {k, v} -> {Sanitize.sanitize(k), Sanitize.sanitize(v)} end)
  end

  defp sanitize_metadata(_other), do: %{}
end
