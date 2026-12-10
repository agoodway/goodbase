defmodule GoodBase.Issues.IncidentReporter do
  @moduledoc """
  Dispatches incident creation and resolution calls to GoodIssues Cloud via
  `GoodissuesEx` under `GoodBase.Issues.TaskSupervisor` with bounded in-flight
  admission and automatic OpenTelemetry `trace_id` injection.
  """

  require Logger

  alias GoodBase.Issues.Config
  alias GoodBase.Issues.Otel.TraceId

  @doc """
  Creates an incident via `GoodissuesEx.create_incident/2`.

  Dispatches asynchronously under `GoodBase.Issues.TaskSupervisor` by default;
  pass `async: false` to execute synchronously, or `notify: pid, key: term` to
  receive `{:incident_result, key, result}` on completion.
  """
  @spec create_incident(CanOpener.Client.t(), map(), keyword()) ::
          {:ok, pid()} | {:ok, map()} | {:error, term()} | :dropped
  def create_incident(client, payload, opts \\ []) do
    payload = maybe_inject_trace_id(payload)

    if opts[:async] == false do
      GoodissuesEx.create_incident(client, payload)
    else
      dispatch_async(fn -> GoodissuesEx.create_incident(client, payload) end, opts)
    end
  end

  @doc """
  Resolves an incident via `GoodissuesEx.resolve_incident/2`.

  Dispatches asynchronously by default; pass `async: false` to run synchronously.
  """
  @spec resolve_incident(CanOpener.Client.t(), String.t(), keyword()) ::
          {:ok, pid()} | {:ok, map()} | {:error, term()} | :dropped
  def resolve_incident(client, incident_id, opts \\ []) do
    if opts[:async] == false do
      GoodissuesEx.resolve_incident(client, incident_id)
    else
      dispatch_async(fn -> GoodissuesEx.resolve_incident(client, incident_id) end, opts)
    end
  end

  @doc "Extracts the incident ID string from a `create_incident` response."
  @spec extract_incident_id({:ok, map() | struct()} | {:error, term()}) ::
          {:ok, String.t()} | :error
  def extract_incident_id({:ok, %{"data" => %{"id" => id}}}) when is_binary(id), do: {:ok, id}
  def extract_incident_id({:ok, %{data: %{id: id}}}) when is_binary(id), do: {:ok, id}
  def extract_incident_id(_other), do: :error

  @doc """
  Resolves a tracked incident and updates `active_incidents` synchronously, or
  dispatches an async resolution that notifies the caller when done.
  """
  @spec resolve_active_incident(CanOpener.Client.t(), map(), term(), String.t(), keyword()) ::
          map()
  def resolve_active_incident(client, active_incidents, key, incident_id, opts) do
    if opts[:async] == false do
      case resolve_incident(client, incident_id, async: false) do
        {:ok, _response} -> Map.delete(active_incidents, key)
        _other -> active_incidents
      end
    else
      resolve_incident(client, incident_id, notify: opts[:notify], key: {:resolve, key})
      active_incidents
    end
  end

  @doc "Applies an `{:incident_result, ...}` message to an `active_incidents` map."
  @spec apply_incident_result(map(), term(), term(), String.t()) :: map()
  def apply_incident_result(active_incidents, {:resolve, key}, {:ok, _response}, _source) do
    Map.delete(active_incidents, key)
  end

  def apply_incident_result(active_incidents, {:resolve, key}, _other, source) do
    Logger.warning("#{source}: Failed to resolve incident for #{inspect(key)}")
    active_incidents
  end

  def apply_incident_result(active_incidents, key, result, source) do
    case extract_incident_id(result) do
      {:ok, incident_id} ->
        Map.put(active_incidents, key, incident_id)

      :error ->
        Logger.warning("#{source}: Failed to extract incident ID for #{inspect(key)}")
        active_incidents
    end
  end

  @doc "Resolves the local hostname via `hostname_fun`, falling back to `node()`."
  @spec resolve_hostname((-> {:ok, charlist()} | {:error, term()})) :: String.t()
  def resolve_hostname(hostname_fun) do
    case hostname_fun.() do
      {:ok, hostname} -> to_string(hostname)
      {:error, _reason} -> to_string(node())
    end
  end

  defp maybe_inject_trace_id(payload) do
    if Map.has_key?(payload, :trace_id) or Map.has_key?(payload, "trace_id") do
      payload
    else
      case TraceId.from_span_context() do
        nil -> payload
        trace_id -> Map.put(payload, :trace_id, trace_id)
      end
    end
  end

  defp dispatch_async(fun, opts) do
    cond do
      Process.whereis(GoodBase.Issues.TaskSupervisor) == nil ->
        Logger.warning("GoodBase.Issues.IncidentReporter: TaskSupervisor unavailable, dropping")
        :dropped

      too_many_in_flight_tasks?() ->
        Logger.warning("GoodBase.Issues.IncidentReporter: Too many in-flight tasks, dropping")
        :dropped

      true ->
        start_task(fun, opts)
    end
  end

  defp too_many_in_flight_tasks? do
    GoodBase.Issues.TaskSupervisor
    |> Task.Supervisor.children()
    |> length()
    |> Kernel.>=(Config.cloud_max_in_flight())
  end

  defp start_task(fun, opts) do
    case Task.Supervisor.start_child(GoodBase.Issues.TaskSupervisor, task_fun(fun, opts)) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, reason} ->
        Logger.error(
          "GoodBase.Issues.IncidentReporter: Failed to dispatch task: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp task_fun(fun, opts) do
    case notify_pid(opts[:notify]) do
      nil ->
        fun

      pid ->
        key = opts[:key]

        fn ->
          result = fun.()
          send(pid, {:incident_result, key, result})
          result
        end
    end
  end

  defp notify_pid(pid) when is_pid(pid), do: pid
  defp notify_pid(name) when is_atom(name) and not is_nil(name), do: name
  defp notify_pid(nil), do: nil

  defp notify_pid(value) do
    Logger.warning(
      "GoodBase.Issues.IncidentReporter: Invalid notify option: #{inspect(value)}, ignoring"
    )

    nil
  end
end
