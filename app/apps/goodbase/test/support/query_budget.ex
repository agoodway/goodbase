defmodule GoodBase.QueryBudget do
  @moduledoc """
  Asserts how many `GoodBase.Repo` queries a call makes.

      import GoodBase.QueryBudget

      member = assert_query_budget(3, fn -> Accounts.get_account_member(id) end)

  A query counts when it emits `[:goodbase, :repo, :query]` from the test
  process or from a process that lists the test process in `:"$callers"`.
  That covers tasks started with `Task`, and LiveViews and LiveComponents
  driven by `Phoenix.LiveViewTest`, whose processes take the test process as
  their caller. Queries from unrelated processes, such as other tests or
  background workers in shared sandbox mode, never count.

  Every round trip counts, including `begin` and `commit`. Work a LiveView
  does after `fun` returns, such as a `handle_info/2` it sent itself, falls
  outside the budget; call `render(view)` inside `fun` to include it.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  @event [:goodbase, :repo, :query]

  @doc """
  Runs `fun`, fails when it makes more than `max` queries, and returns its
  result. The failure lists each query's source table and operation, never
  its SQL or parameters.
  """
  @spec assert_query_budget(non_neg_integer(), (-> result)) :: result when result: var
  def assert_query_budget(max, fun) when is_integer(max) and max >= 0 and is_function(fun, 0) do
    {result, queries} = measure(fun)
    assert_within_budget(max, queries)
    result
  end

  @doc "Fails when `queries`, as `measure/1` returns them, are more than `max`."
  @spec assert_within_budget(non_neg_integer(), [String.t()]) :: :ok
  def assert_within_budget(max, queries) when is_integer(max) and max >= 0 do
    count = length(queries)

    if count > max do
      flunk("""
      expected at most #{max} #{noun(max)}, got #{count}:
      #{Enum.map_join(queries, "\n", &("  " <> &1))}
      """)
    end

    :ok
  end

  @doc "Runs `fun` and returns its result with a description of each query it made."
  @spec measure((-> result)) :: {result, [String.t()]} when result: var
  def measure(fun) when is_function(fun, 0) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, @event, &__MODULE__.handle_event/4, {self(), id})

    result =
      try do
        fun.()
      after
        :telemetry.detach(id)
      end

    {result, drain(id, [])}
  end

  @doc false
  def handle_event(_event, _measurements, metadata, {owner, id}) do
    if self() == owner or owner in Process.get(:"$callers", []) do
      send(owner, {id, describe(metadata)})
    end
  end

  defp drain(id, acc) do
    receive do
      {^id, query} -> drain(id, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp describe(metadata) do
    operation = operation(metadata[:query])

    case metadata[:source] do
      nil -> operation
      source -> "#{operation} #{source}"
    end
  end

  defp operation(sql) when is_binary(sql) do
    case Regex.run(~r/\A\s*(\w+)/, sql) do
      [_, word] -> String.downcase(word)
      nil -> "query"
    end
  end

  defp operation(_), do: "query"

  defp noun(1), do: "query"
  defp noun(_), do: "queries"
end
