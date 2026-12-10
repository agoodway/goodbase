defmodule GoodBase.Issues.CloudForwarder do
  @moduledoc """
  Forwards normalized `GoodBase.Issues.Event` payloads to GoodIssues Cloud via
  `GoodissuesEx.create_error/2`, independently of local Postgres persistence.

  Uses an ETS admission counter with `GoodBase.Issues.TaskSupervisor` so cloud
  slowdowns never block callers or accumulate unbounded tasks.
  """
  use GenServer

  require Logger

  alias GoodBase.Issues.{Config, Event}

  @dropped [:goodbase_issues, :cloud, :dropped]
  @failed [:goodbase_issues, :cloud, :failed]

  @doc "Starts the cloud forwarder admission-table owner."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @doc """
  Forwards an event to GoodIssues Cloud when cloud credentials are configured.

  Returns `:disabled` when cloud forwarding is off or unconfigured, `:ok` on
  dispatch or sync success, `:dropped` when saturated, or `{:error, reason}`.
  """
  @spec forward(Event.t(), keyword()) :: :ok | :disabled | :dropped | {:error, term()}
  def forward(%Event{} = event, opts \\ []) do
    case Config.cloud_config() do
      :disabled ->
        :disabled

      {:ok, config} ->
        async? = Keyword.get(opts, :async, config.async)
        payload = Event.to_cloud_payload(event, config.project_id)

        if async? do
          dispatch_async(payload, config, event.source)
        else
          send_now(payload, config, event.source)
        end
    end
  end

  @doc "Sends a cloud error payload synchronously via `GoodissuesEx.create_error/2`."
  @spec send_now(map(), Config.cloud_config(), String.t()) :: :ok | {:error, term()}
  def send_now(payload, config, source \\ "server") do
    case GoodissuesEx.create_error(config.client, payload) do
      {:ok, _response} ->
        :ok

      {:error, reason} ->
        :telemetry.execute(@failed, %{count: 1}, %{source: source})

        Logger.warning(
          "GoodBase.Issues.CloudForwarder: create_error failed (#{inspect(reason, limit: 10, printable_limit: 200)})"
        )

        {:error, reason}
    end
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    table = :ets.new(name, [:named_table, :public, :set, write_concurrency: true])
    :ets.insert(table, {:in_flight, 0})
    {:ok, %{name: name, table: table}}
  end

  defp dispatch_async(payload, config, source) do
    cond do
      Process.whereis(GoodBase.Issues.TaskSupervisor) == nil ->
        :telemetry.execute(@dropped, %{count: 1}, %{reason: :unavailable, source: source})
        :dropped

      reserve_slot(config.max_in_flight) == :full ->
        :telemetry.execute(@dropped, %{count: 1}, %{reason: :saturated, source: source})
        :dropped

      true ->
        start_task(payload, config, source)
    end
  end

  defp start_task(payload, config, source) do
    case Task.Supervisor.start_child(GoodBase.Issues.TaskSupervisor, fn ->
           try do
             send_now(payload, config, source)
           after
             release_slot()
           end
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        release_slot()
        {:error, reason}
    end
  end

  defp reserve_slot(max_in_flight) do
    count = :ets.update_counter(__MODULE__, :in_flight, {2, 1}, {:in_flight, 0})

    if count <= max_in_flight do
      :ok
    else
      release_slot()
      :full
    end
  rescue
    ArgumentError -> :full
  end

  defp release_slot do
    :ets.update_counter(__MODULE__, :in_flight, {2, -1, 0, 0}, {:in_flight, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end
end
