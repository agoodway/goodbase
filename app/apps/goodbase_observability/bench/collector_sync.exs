Code.require_file("../../goodbase/bench/instrumentation_sync.exs", __DIR__)

defmodule GoodBase.Observability.CollectorSync.Operations do
  @moduledoc """
  The most operations a catalog observes. `members.invite` comes last in term
  order, so the handler's map lookup compares every other key first.
  """
  @behaviour GoodBase.Features.Source

  def names(count),
    do: Enum.map(1..(count - 1)//1, &"bench.operation#{&1}") ++ ["members.invite"]

  @impl true
  def feature do
    %{
      id: "bench",
      units: [
        %{
          id: "bench.observed",
          name: "Observed operations",
          operations: :persistent_term.get(__MODULE__),
          outcomes: %{success: "the call is counted"}
        }
      ]
    }
  end

  @doc "Publishes a catalog that observes `count` operations, `members.invite` last."
  def publish!(count) do
    :persistent_term.put(__MODULE__, names(count))
    GoodBase.Features.publish!(sources: [{"bench", __MODULE__}], strict: true)
  end
end

defmodule GoodBase.Observability.CollectorSync do
  @moduledoc """
  Scenarios for the caller cost of `GoodBase.Instrumentation` with the collector
  attached, observing one operation and the most a catalog allows. Each input
  name ends in its catalog size, such as `valid_ok.operations_32`, so a handler
  whose cost grows with the catalog shows it. `run/1` follows
  `GoodBase.InstrumentationSync.run/1`.
  """
  import GoodBase.InstrumentationSync, except: [run: 1, deltas: 0, inputs: 0]
  alias GoodBase.Features
  alias GoodBase.Features.Catalog
  alias GoodBase.InstrumentationSync
  alias GoodBase.Observability.Collector
  alias GoodBase.Observability.CollectorSync.Operations

  @stop [:goodbase, :operation, :stop]
  @outcomes %{"valid_ok" => "success", "invalid_changeset" => "invalid"}

  def deltas, do: [{"collector_attached", "collector_bare"}]

  @doc "Catalog sizes, each measured with its own catalog and collector."
  def counts, do: [1, Catalog.limit()]

  @doc "Inputs for a catalog of `count` operations."
  def inputs(count),
    do: for({name, input} <- InstrumentationSync.inputs(), do: {input(name, count), input})

  defp input(name, count), do: "#{name}.operations_#{count}"

  @doc "Proves exact recording with one collector, then measures each catalog with a fresh one."
  def run(measure) do
    start()
    Operations.publish!(Catalog.limit())
    recording = record(Enum.map(InstrumentationSync.inputs(), &with_event/1))
    {results, checks} = Enum.unzip(for count <- counts(), do: measured(measure, count))
    {Enum.concat(results), recording ++ Enum.concat(checks) ++ boundary("collector")}
  end

  defp measured(measure, count) do
    Operations.publish!(count)
    scope = "measured/operations_#{count}"
    inputs = Enum.map(inputs(count), &with_event/1)

    {{result, points, unchanged}, recorded, checks} =
      collect(scope, fn -> measure(measure, scenarios(), attached(inputs)) end)

    # The timed operation is the last of `count`, as in the largest catalog.
    observed =
      {"catalog.observed", scope, {count, {:ok, count - 1}},
       {map_size(Features.observed()), Features.slot("members.invite", 1)}}

    {result, [observed | unchanged] ++ missing(scope, count, points, recorded) ++ checks}
  end

  defp scenarios do
    [
      {"collector_bare", &bare/1},
      {"collector_attached", &operation/1},
      {"collector_handle_event_only",
       &Collector.handle_event(@stop, &1.measurements, &1.metadata, &1.config)}
    ]
  end

  # 8,000 successes and 2,000 invalid outcomes, interleaved.
  defp record([{_, valid}, {_, invalid}]) do
    calls = for i <- 1..10_000, do: if(rem(i, 5) == 0, do: invalid, else: valid)

    {unchanged, recorded, checks} =
      collect("recording", fn -> Enum.count(calls, &(operation(&1) === &1.expected)) end)

    [
      {"result.unchanged", "recording", 10_000, unchanged},
      {"observations.recorded", "recording", %{"success" => 8_000, "invalid" => 2_000}, recorded}
      | checks
    ]
  end

  # Benchee does not count its warmup calls, so its samples are a lower bound.
  defp missing(scope, count, points, recorded) do
    for {name, outcome} <- @outcomes, input = input(name, count) do
      calls =
        for %{"input" => ^input, "statistic" => "p50"} = point <- points,
            point["scenario"] != "collector_bare",
            do: point["n"]

      observed = max(Enum.sum(calls) - Map.get(recorded, outcome, 0), 0)
      {"observations.missing", "#{scope}/#{outcome}", 0, observed}
    end
  end

  # Runs `fun` with one collector, drains every count and proves nothing is left.
  defp collect(scope, fun) do
    {:ok, pid} = Collector.start_link([])

    expected =
      for phase <- [:exception, :stop], do: "#{inspect({Collector, :operations})} #{phase}"

    before = {"handlers.exact", scope <> "/before", expected, handlers()}
    value = fun.()
    later = {"handlers.exact", scope <> "/after", expected, handlers()}
    recorded = drain(%{})

    lost =
      Map.take(Collector.status(), [:dropped, :evictions, :handler_failures, :skipped_minutes])

    tables = for table <- :ets.all(), :ets.info(table, :owner) == pid, do: table
    GenServer.stop(pid)

    {value, recorded,
     [
       before,
       later,
       {"observations.lost", scope,
        %{"dropped" => 0, "evictions" => 0, "handler_failures" => 0, "skipped_minutes" => 0},
        Map.new(lost, fn {key, count} -> {Atom.to_string(key), count} end)},
       {"collector.released", scope, 0,
        length(handlers()) + length(:telemetry.list_handlers([:telemetry, :handler, :failure])) +
          Enum.count(tables, &(:ets.info(&1) != :undefined))}
     ]}
  end

  # A shutdown checkout returns queued minutes first, so a minute that ends
  # while draining is not lost.
  defp drain(totals) do
    case Collector.checkout(:shutdown) do
      :empty ->
        totals

      {:ok, batch, _gaps} ->
        :ok = Collector.ack(batch.batch_id)

        batch.rows
        |> Enum.reduce(totals, fn row, acc ->
          Map.update(acc, row.outcome, row.count, &(&1 + row.count))
        end)
        |> drain()
    end
  end

  # Captures the event a real operation emits, so the handler-only path sees
  # current metadata. A fixed 5 ms duration keeps its histogram bin constant.
  defp with_event({name, input}) do
    :ok = :telemetry.attach(__MODULE__, @stop, &__MODULE__.forward/4, self())
    operation(input)
    :ok = :telemetry.detach(__MODULE__)

    receive do
      {__MODULE__, measurements, metadata} ->
        duration = System.convert_time_unit(5, :millisecond, :native)

        {name,
         Map.merge(input, %{
           measurements: %{measurements | duration: duration},
           metadata: metadata,
           returns: %{"collector_handle_event_only" => :ok}
         })}
    end
  end

  @doc false
  def forward(_event, measurements, metadata, owner),
    do: send(owner, {__MODULE__, measurements, metadata})

  # The handler's config holds the running collector's tables.
  defp attached(inputs) do
    [config] =
      for %{id: {Collector, :operations}} = handler <- :telemetry.list_handlers(@stop),
          do: handler.config

    for {name, input} <- inputs, do: {name, Map.put(input, :config, config)}
  end
end
