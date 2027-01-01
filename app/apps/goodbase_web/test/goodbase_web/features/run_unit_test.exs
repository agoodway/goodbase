defmodule GoodBaseWeb.Features.RunUnitTest do
  # Drives run_unit with stand-in calls on the members.add unit, whose first
  # operation is members.invite revision 1. The ctx tags are set by hand, so
  # the results formatter records none of these tests.
  use GoodBase.DataCase, async: true

  alias GoodBase.Instrumentation

  defp ctx(ctx, outcome), do: Map.merge(ctx, %{unit: "members.add", outcome: outcome})

  defp invite(outcome, opts \\ []),
    do:
      Instrumentation.operation(
        nil,
        "members.invite",
        [classify: fn _ -> outcome end] ++ opts,
        fn -> outcome end
      )

  defp query, do: Repo.query!("SELECT 1")

  defp fails(pattern, fun), do: assert_raise(ExUnit.AssertionError, pattern, fun)

  test "returns the call's result when the first operation ends once with the tagged outcome",
       ctx do
    assert :invalid =
             run_unit(ctx(ctx, :invalid), [max_queries: 1], fn ->
               query()
               invite(:invalid)
             end)
  end

  test "ignores operations the unit doesn't list", ctx do
    result =
      run_unit(ctx(ctx, :success), [max_queries: 0], fn ->
        Instrumentation.operation(nil, "upstream.new_step", [], fn -> :ok end)
        invite(:success)
      end)

    assert result == :success
  end

  test "counts an operation that ends in a process the test started", ctx do
    run_unit(ctx(ctx, :success), [max_queries: 0], fn ->
      Task.async(fn -> invite(:success) end) |> Task.await()
    end)
  end

  test "ignores an operation from a process the test didn't start", ctx do
    parent = self()

    spawn(fn ->
      receive do
        :go -> send(parent, {:ended, invite(:success)})
      end
    end)
    |> then(fn pid ->
      fails(~r/"members.invite" never ended/, fn ->
        run_unit(ctx(ctx, :success), [max_queries: 0], fn ->
          send(pid, :go)
          assert_receive {:ended, :success}
        end)
      end)
    end)
  end

  test "fails when the outcome differs from the tag, naming both", ctx do
    fails(~r/members.add \(:success\): "members.invite" ended :invalid.*outcome: :invalid/, fn ->
      run_unit(ctx(ctx, :success), [max_queries: 0], fn -> invite(:invalid) end)
    end)
  end

  test "fails when the first operation never ends", ctx do
    fails(~r/run_unit_test.exs:\d+: members.add \(:success\): "members.invite" never ended/, fn ->
      run_unit(ctx(ctx, :success), [max_queries: 0], fn -> :ok end)
    end)
  end

  test "fails when the first operation ends twice", ctx do
    fails(~r/ended 2 times \(:success, :success\)/, fn ->
      run_unit(ctx(ctx, :success), [max_queries: 0], fn ->
        invite(:success)
        invite(:success)
      end)
    end)
  end

  test "fails when the operation's revision differs from the unit's", ctx do
    fails(~r/ended at revision 2, but the unit declares revision 1/, fn ->
      run_unit(ctx(ctx, :success), [max_queries: 0], fn -> invite(:success, revision: 2) end)
    end)
  end

  test "needs no query budget", ctx do
    result =
      run_unit(ctx(ctx, :success), fn ->
        query()
        invite(:success)
      end)

    assert result == :success
  end

  test "fails over the query budget, listing the queries", ctx do
    fails(~r/expected at most 1 query, got 2/, fn ->
      run_unit(ctx(ctx, :success), [max_queries: 1], fn ->
        query()
        query()
        invite(:success)
      end)
    end)
  end

  test "fails on an unknown unit or an undeclared outcome, naming the fix", ctx do
    fails(~r/"members.nope" is not a unit in the feature catalog\. Units: .*members\.add/, fn ->
      run_unit(Map.merge(ctx, %{unit: "members.nope", outcome: :success}), [max_queries: 0], fn ->
        :ok
      end)
    end)

    fails(~r/members.add declares no outcome :cancelled\. Tag one of/, fn ->
      run_unit(ctx(ctx, :cancelled), [max_queries: 0], fn -> :ok end)
    end)

    fails(~r/run_unit needs @tag unit: and outcome:/, fn ->
      run_unit(ctx, [max_queries: 0], fn -> :ok end)
    end)

    fails(~r/run_unit takes no options or \[max_queries: n\]/, fn ->
      run_unit(ctx(ctx, :success), [max: 1], fn -> :ok end)
    end)
  end

  test "fails when one test runs the unit twice", ctx do
    run_unit(ctx(ctx, :success), [max_queries: 0], fn -> invite(:success) end)

    fails(~r/run_unit ran twice in one test/, fn ->
      run_unit(ctx(ctx, :success), [max_queries: 0], fn -> invite(:success) end)
    end)
  end
end
