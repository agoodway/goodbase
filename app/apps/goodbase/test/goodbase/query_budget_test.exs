defmodule GoodBase.QueryBudgetTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.QueryBudget

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.User

  setup do
    %{user: user_fixture()}
  end

  defp lookup(user), do: Repo.get_by!(User, email: user.email)

  test "returns the result when the call stays within its budget", %{user: user} do
    assert %User{id: id} = assert_query_budget(1, fn -> lookup(user) end)
    assert id == user.id
    assert :ok = assert_query_budget(0, fn -> :ok end)
  end

  test "one extra query fails with each query's operation and source, not its parameters",
       %{user: user} do
    error =
      assert_raise ExUnit.AssertionError, fn ->
        assert_query_budget(1, fn ->
          lookup(user)
          lookup(user)
        end)
      end

    assert error.message =~ "expected at most 1 query, got 2:"
    assert length(Regex.scan(~r/^  select users$/m, error.message)) == 2
    refute error.message =~ user.email
  end

  test "lists transaction round trips without a source", %{user: user} do
    error =
      assert_raise ExUnit.AssertionError, fn ->
        assert_query_budget(0, fn -> Repo.transaction(fn -> lookup(user) end) end)
      end

    assert error.message =~ ~r/^  begin\n  select users\n  commit$/m
  end

  test "counts queries from processes that list the test as a caller", %{user: user} do
    assert_raise ExUnit.AssertionError, ~r/got 2:/, fn ->
      assert_query_budget(1, fn ->
        lookup(user)
        Task.await(Task.async(fn -> lookup(user) end))
      end)
    end
  end

  test "ignores queries from unrelated processes", %{user: user} do
    test = self()

    unrelated =
      spawn(fn ->
        receive do
          :go -> send(test, {:done, lookup(user)})
        end
      end)

    Sandbox.allow(Repo, test, unrelated)

    assert_query_budget(0, fn ->
      send(unrelated, :go)
      assert_receive {:done, %User{}}
    end)
  end

  test "detaches its handler when the call raises" do
    assert_raise RuntimeError, fn ->
      assert_query_budget(1, fn ->
        assert [_] = own_handlers()
        raise "boom"
      end)
    end

    assert [] = own_handlers()
  end

  defp own_handlers do
    test = self()

    for %{config: {^test, _}} = handler <- :telemetry.list_handlers([:goodbase, :repo, :query]),
        do: handler
  end
end
