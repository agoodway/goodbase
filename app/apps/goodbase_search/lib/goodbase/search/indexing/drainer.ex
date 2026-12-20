defmodule GoodBase.Search.Indexing.Drainer do
  @moduledoc """
  Periodic drain on `goodbase_search:drain` nodes. Drains at startup and on every
  tick, even without notifications, PgFlow or application callbacks. Starts
  the PgFlow worker for `GoodBase.Search.Indexing.Job` when PgFlow runs, so
  committed requests can also be processed sooner.
  """
  use GenServer
  require Logger
  alias GoodBase.Search.Indexing.{Job, Pipeline, Scheduled, Target}
  alias GoodBase.Search.Plugin

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Whether a drainer is running on this node."
  def running?, do: Process.whereis(__MODULE__) != nil

  @doc "Runs one drain pass now and waits for it."
  def drain_now(server \\ __MODULE__), do: GenServer.call(server, :drain, :infinity)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, Pipeline.settings().drain_interval)
    targets = Keyword.get_lazy(opts, :targets, &Target.async/0)
    worker = if Keyword.get(opts, :pgflow, true), do: start_worker(), else: :disabled
    send(self(), :tick)
    {:ok, %{interval: interval, targets: targets, worker: worker}}
  end

  defp start_worker do
    result =
      if Plugin.umbrella?(),
        do: GoodBase.PgFlow.start_worker(Job, workload: {:goodbase_search, :drain}),
        else: GoodBase.PgFlow.start_plugin_worker("goodbase.search", "search_drain", Job)

    case result do
      {:ok, pid} ->
        {:ok, pid}

      :disabled ->
        :disabled

      {:error, reason} ->
        Logger.warning(
          "search drain worker unavailable: #{inspect(reason)}; using the timer only"
        )

        {:error, reason}
    end
  end

  @impl true
  def handle_info(:tick, state) do
    run(state)
    Process.send_after(self(), :tick, state.interval)
    {:noreply, state}
  end

  @impl true
  def handle_call(:drain, _from, state), do: {:reply, run(state), state}

  defp run(state) do
    settings = Pipeline.settings()

    for %{index: %{track: :scheduled}} = target <- state.targets,
        do: sweep(target, settings)

    Pipeline.drain(state.targets, 10)
  rescue
    error ->
      Logger.warning("search drain pass failed: #{inspect(error.__struct__)}")
      %{error: 1}
  end

  defp sweep(target, settings) do
    case Scheduled.advance(target, settings.batch_size, settings.scheduled_interval) do
      {:ok, _} -> :ok
      {:error, reason} -> Logger.warning("search sweep failed for #{target.key}: #{reason}")
    end
  rescue
    error -> Logger.warning("search sweep failed for #{target.key}: #{inspect(error.__struct__)}")
  end
end
