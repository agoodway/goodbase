defmodule GoodBase.Features.Testing do
  @moduledoc """
  Tests a unit's outcome through any entry point: a page, an API route or a
  job. Tag the test with the unit and the outcome it proves, run the call
  in `run_unit/3`, then assert the stored state the outcome promises:

      @tag unit: "orders.checkout", outcome: :rejected
      test "someone without the permission orders nothing", ctx do
        run_unit(ctx, fn -> Orders.checkout(ctx.scope, attrs()) end)
        assert orders(ctx.account) == []
      end

  `GoodBaseWeb.ConnCase` and `GoodBase.DataCase` import it. The tags may
  also come from `@moduletag` or `@describetag`. `GoodBase.Features.ResultsFormatter`
  records each tagged test's result for `mix goodbase.units`.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  alias GoodBase.{Features, QueryBudget}
  alias GoodBase.Features.{Catalog, ResultsFormatter, TagCheck}

  @events [[:goodbase, :operation, :stop], [:goodbase, :operation, :exception]]
  @ran {__MODULE__, :ran}

  @doc """
  Runs `fun` and returns its result. Fails unless the tagged unit's first
  operation ended exactly once during `fun`, with the tagged outcome.

  The units report shows how many queries `fun` made. Pass `max_queries: n` to
  also fail when it makes more.

  Operations the unit doesn't list are ignored, so an upstream update that
  adds one never breaks the test. Events and queries count when they come
  from the test process or a process it started, such as a LiveView driven
  by `Phoenix.LiveViewTest` or a `Task`. End `fun` with `render(view)` to
  include messages a LiveView sends itself.
  """
  @spec run_unit(map(), [max_queries: non_neg_integer()], (-> result)) :: result
        when result: var
  def run_unit(ctx, opts \\ [], fun) when is_map(ctx) and is_list(opts) and is_function(fun, 0) do
    max = max_queries!(ctx, opts)
    {unit, outcome} = tagged!(ctx)
    once!(ctx)

    {name, revision} = hd(unit.operations)
    {result, queries, ended} = capture(name, fun)
    ResultsFormatter.record(ctx, length(queries), max)

    case ended do
      [{^revision, ^outcome}] ->
        :ok

      [] ->
        fail!(
          ctx,
          unit,
          outcome,
          "#{inspect(name)} never ended. Call the code that runs Instrumentation.operation(scope, #{inspect(name)}, ...) inside fun, or make the unit's first operation the one fun runs, in #{unit.source}"
        )

      [{^revision, other}] ->
        fail!(
          ctx,
          unit,
          outcome,
          "#{inspect(name)} ended #{inspect(other)}. Change the input so it ends #{inspect(outcome)}, or tag the test outcome: #{inspect(other)}"
        )

      [{other, _}] ->
        fail!(
          ctx,
          unit,
          outcome,
          "#{inspect(name)} ended at revision #{other}, but the unit declares revision #{revision}. Make the revisions match in #{unit.source} or in the Instrumentation.operation call"
        )

      many ->
        fail!(
          ctx,
          unit,
          outcome,
          "#{inspect(name)} ended #{length(many)} times (#{Enum.map_join(many, ", ", &inspect(elem(&1, 1)))}). Make fun run the unit once"
        )
    end

    if max, do: QueryBudget.assert_within_budget(max, queries)
    result
  end

  defp max_queries!(ctx, opts) do
    case opts do
      [] ->
        nil

      [max_queries: max] when is_integer(max) and max >= 0 ->
        max

      _ ->
        flunk(
          "#{where(ctx)}: run_unit takes no options or [max_queries: n], got #{inspect(opts)}. Set n to the most queries the call may make"
        )
    end
  end

  defp tagged!(ctx) do
    with {:ok, id} <- tag(ctx, :unit),
         {:ok, outcome} <- tag(ctx, :outcome),
         {:ok, unit} <- unit(id),
         :ok <- declared(unit, outcome) do
      {unit, outcome}
    else
      {:error, message} -> flunk("#{where(ctx)}: #{message}")
    end
  end

  defp tag(ctx, key) do
    case Map.get(ctx, key) do
      nil ->
        {:error,
         "run_unit needs @tag unit: and outcome:, such as @tag unit: \"orders.checkout\", outcome: :success. This test has no #{key}"}

      value ->
        {:ok, value}
    end
  end

  defp unit(id) do
    catalog = Features.catalog()

    case Catalog.fetch_unit(catalog, id) do
      {:ok, unit} ->
        {:ok, unit}

      :error ->
        {:error,
         "#{inspect(id)} is not a unit in the feature catalog. #{known(catalog)}Fix the tag, or declare the unit in a GoodBase.Features.Source registered under config :goodbase, :extra_feature_sources"}
    end
  end

  defp known(%{units: []}), do: ""
  defp known(%{units: units}), do: "Units: #{Enum.map_join(units, ", ", & &1.id)}. "

  defp declared(unit, outcome) do
    if Map.has_key?(unit.outcomes, outcome),
      do: :ok,
      else:
        {:error,
         "#{unit.id} declares no outcome #{inspect(outcome)}. Tag one of #{TagCheck.declared(unit)}, or declare it in #{unit.source}"}
  end

  defp once!(ctx) do
    if Process.put(@ran, true) do
      flunk(
        "#{where(ctx)}: run_unit ran twice in one test. Each test proves one outcome with one call, so split it"
      )
    end
  end

  defp capture(name, fun) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach_many(id, @events, &__MODULE__.handle_event/4, {self(), id, name})

    {result, queries} =
      try do
        QueryBudget.measure(fun)
      after
        :telemetry.detach(id)
      end

    {result, queries, drain(id, [])}
  end

  @doc false
  def handle_event(_event, _measurements, %{name: name} = metadata, {owner, id, name}) do
    if self() == owner or owner in Process.get(:"$callers", []),
      do: send(owner, {id, {metadata[:revision], metadata[:outcome]}})

    :ok
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  defp drain(id, acc) do
    receive do
      {^id, ended} -> drain(id, [ended | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp fail!(ctx, unit, outcome, message),
    do: flunk("#{where(ctx)}: #{unit.id} (#{inspect(outcome)}): #{message}")

  defp where(ctx) do
    case ctx do
      %{file: file, line: line} -> "#{Path.relative_to_cwd(file)}:#{line}"
      _ -> "run_unit"
    end
  end
end
