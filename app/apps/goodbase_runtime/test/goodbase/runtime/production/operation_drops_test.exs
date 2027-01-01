defmodule GoodBase.Runtime.Production.OperationDropsTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Production.{OperationDrops, Policy}

  @form {"GoodBaseWeb.AccountUserFormComponent", "save"}
  @operation {"members.invite", 1}
  @now ~U[2026-12-24 12:00:00.000000Z]

  setup_all do
    {f, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    [a, b] = f.policy[:accounts]
    b = Map.merge(b, %{aliases: %{@form => "members.add"}, capture_units: ["members.add"]})
    {:ok, policy} = Policy.parse(Keyword.put(f.policy, :accounts, [a, b]))
    %{policy: policy, account: b.id, foreign: a.id}
  end

  defp event(account, at, invite \\ %{"status" => "incomplete"}) do
    %{account_id: account, action: "members.add", triggered_at: at, duration_us: 60_000_000}
    |> Map.merge(if invite, do: %{detail: invite}, else: %{})
  end

  defp complete(build, at) do
    %{"status" => "complete", "build_id" => build, "completed_at" => DateTime.to_iso8601(at)}
  end

  defp ago(seconds), do: DateTime.add(@now, -seconds)

  defp dropped?(history, c, build, from, to),
    do:
      OperationDrops.dropped?(history, c.account, {@operation, build}, {ago(from), ago(to)}, @now)

  test "only an opted-in account's invitation alias is recorded", c do
    for event <- [event(c.foreign, @now), %{event(c.account, @now) | action: "update"}] do
      assert OperationDrops.record(%{}, c.policy, event, @now) == %{}
    end
  end

  test "a known completion matches its build within the half-open window", c do
    event = event(c.account, ago(0), complete("one", ago(60)))
    history = OperationDrops.record(%{}, c.policy, event, @now)
    assert dropped?(history, c, "one", 60, 0)
    refute dropped?(history, c, "one", 120, 60)
    refute dropped?(history, c, "two", 60, 0)
    assert dropped?(history, c, nil, 60, 0)

    window = {ago(60), ago(0)}
    other = {{"members.remove", 1}, nil}
    refute OperationDrops.dropped?(history, c.account, other, window, @now)
  end

  test "missing detail matches every build wherever the callback overlaps", c do
    for invite <- [nil, %{"status" => "ambiguous"}] do
      history =
        OperationDrops.record(%{}, c.policy, event(c.account, ago(90), invite), @now)

      assert dropped?(history, c, "any", 180, 120)
      assert dropped?(history, c, "any", 120, 60)
      refute dropped?(history, c, "any", 60, 0)
      refute dropped?(history, c, "any", 240, 150)
    end
  end

  test "overflow keeps every loss, and only the oldest drops lose precision", c do
    minutes = 1..600

    history =
      Enum.reduce(minutes, %{}, fn n, acc ->
        event = event(c.account, @now, complete("one", ago(n * 120)))
        OperationDrops.record(acc, c.policy, event, @now)
      end)

    assert map_size(history[c.account]) == 513
    assert Enum.all?(minutes, &dropped?(history, c, "one", &1 * 120, &1 * 120 - 60))
    refute dropped?(history, c, "one", 180, 120)
    refute dropped?(history, c, "two", 512 * 120, 0)
    assert dropped?(history, c, "two", 600 * 120, 599 * 120)
    assert OperationDrops.merge(history, history) == history
  end

  test "retention forgets drops that no search can reach", c do
    event = event(c.account, @now, complete("one", ago(3600)))
    history = OperationDrops.record(%{}, c.policy, event, @now)
    assert OperationDrops.prune(history, 3600, @now) == history
    assert OperationDrops.prune(history, 3599, @now) == %{}
  end
end
