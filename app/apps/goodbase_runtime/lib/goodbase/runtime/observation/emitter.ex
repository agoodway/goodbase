defmodule GoodBase.Runtime.Observation.Emitter do
  @moduledoc """
  One attachment owner per local recorder. Start after the store in the same
  generation. Supply a StoreContract module as :store and optional nonblocking
  :repo, :mount_start, :mount_stop and :claim functions. :labels extends the
  Schema vocabulary and :domains maps exact telemetry names to public labels.
  """

  use GenServer

  alias GoodBase.Runtime.Diagnostics.Enrichment.Sources
  alias GoodBase.Runtime.Diagnostics.Equality
  alias GoodBase.Runtime.Observation.Emitter.{Adapter, Context, Projection}
  alias GoodBase.Runtime.Observation.Jobs

  @families [:http, :lv, :domain, :db, :job, :render]

  @doc "Caches this generation's ingress and attaches only configured sources."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Checks attachments and returns enabled sources and their last suspect intervals."
  @spec health() :: map()
  def health, do: GenServer.call(__MODULE__, :health)

  @doc "Binds trusted report projections to the capture generation without exposing its key."
  @spec enrichment(binary(), keyword()) :: map()
  def enrichment(epoch, grants) do
    case current() do
      %{ingress: %{epoch: ^epoch}, equality: policy, sources: sources} ->
        fingerprint =
          if grants[:equality] === true and policy != :disabled,
            do: &Equality.fingerprint(policy, &1, &2, :allowed)

        %{fingerprint: fingerprint, sources: if(grants[:paths] === true, do: sources)}

      _ ->
        %{fingerprint: nil, sources: nil}
    end
  end

  @doc "Captures the current executing span for an explicit local handoff."
  @spec capture_context() :: Context.token() | nil
  def capture_context do
    if config = current(), do: Context.capture(config)
  catch
    _, _ -> nil
  end

  @doc "Runs the function exactly once and restores the caller's context on every exit."
  @spec with_context(term(), (-> result)) :: result when result: var
  def with_context(token, fun) do
    case current() do
      nil -> fun.()
      config -> Adapter.with_context(config, token, fun)
    end
  end

  @doc "Telemetry entry point. An abandoned attachment cannot reach a newer recorder."
  @spec handle_event([atom()], map(), map(), {atom(), :ets.tid()}) :: :ok
  def handle_event(name, measurements, metadata, {family, table}) do
    config = :ets.lookup_element(table, :config, 2)
    Adapter.handle(config, family, name, measurements, metadata)
    :ok
  catch
    _, _ -> :ok
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    store = Keyword.fetch!(opts, :store)

    with {:ok, ingress} <- store.ingress(),
         {:ok, config} <- Projection.config(opts, ingress) do
      :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
      table = :ets.whereis(__MODULE__)
      :ets.insert(table, {:config, config})
      sources = Adapter.sources(config)
      Enum.each(@families, &:telemetry.detach({__MODULE__, &1}))
      Enum.each(sources, fn {family, events} -> attach(table, family, events) end)
      enabled = [:async | Map.keys(sources)]
      enabled = if config.equality == :disabled, do: enabled, else: [:equality | enabled]
      schedule()

      {:ok,
       %{
         table: table,
         enabled: enabled,
         sources: sources,
         checked: Context.now(config),
         gaps: %{}
       }}
    else
      _ -> {:stop, :emitter_unavailable}
    end
  catch
    _, _ -> {:stop, :emitter_unavailable}
  end

  @impl true
  def handle_call(:health, _from, state) do
    state = check(state)
    {:reply, %{enabled: state.enabled, intervals: state.gaps}, state}
  end

  @impl true
  def handle_info(:check, state) do
    state = check(state)
    schedule()
    {:noreply, state}
  end

  @impl true
  def terminate(_, _) do
    Enum.each(@families, &:telemetry.detach({__MODULE__, &1}))
  end

  defp schedule, do: Process.send_after(self(), :check, 1_000)

  defp current do
    :ets.lookup_element(__MODULE__, :config, 2)
  rescue
    ArgumentError -> nil
  end

  defp attach(table, family, events) do
    :ok =
      :telemetry.attach_many(
        {__MODULE__, family},
        events,
        &__MODULE__.handle_event/4,
        {family, table}
      )
  end

  defp check(state) do
    config = current()
    checked = Context.now(config)
    if config.sources, do: Sources.expire(config.sources, checked)
    if config.jobs, do: Jobs.expire(config.jobs, checked)
    missing = Enum.reject(state.sources, &attached?(&1, state.table))
    gaps = if missing == [], do: state.gaps, else: repair(state, config, missing)
    %{state | checked: checked, gaps: gaps}
  end

  defp attached?({family, events}, table) do
    Enum.all?(events, fn name ->
      Enum.any?(
        :telemetry.list_handlers(name),
        &(&1.id == {__MODULE__, family} and &1.config == {family, table})
      )
    end)
  end

  defp repair(state, config, missing) do
    config =
      if Keyword.has_key?(missing, :lv), do: %{config | view_generation: make_ref()}, else: config

    :ets.insert(state.table, {:config, %{config | generation: make_ref()}})

    Enum.reduce(missing, state.gaps, fn {family, events}, gaps ->
      Context.loss(config, family, :handler_down)
      :telemetry.detach({__MODULE__, family})
      attach(state.table, family, events)
      Map.put(gaps, family, {state.checked, Context.now(config)})
    end)
  end
end
