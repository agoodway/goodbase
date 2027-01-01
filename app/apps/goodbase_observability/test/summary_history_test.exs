defmodule GoodBase.Observability.SummaryHistoryTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Features
  alias GoodBase.Observability.{Comparison, MetricsDatabase, Summary}

  @invite {"members.invite", 1}
  @checkout {"orders.checkout", 2}

  setup_all do
    Features.publish!(
      sources: [{"goodbase_web", GoodBaseWeb.Features.Members}, {"test", MetricsDatabase.Orders}],
      strict: true
    )

    on_exit(fn -> Features.publish!() end)
    MetricsDatabase.start!()
  end

  setup %{epoch: e} do
    MetricsDatabase.reset!()
    old = MetricsDatabase.collector(e, "old", "n1")
    new = MetricsDatabase.collector(e, "new", "n2")
    t0 = DateTime.add(MetricsDatabase.current_minute(), -20, :minute)
    at = &DateTime.add(t0, &1, :minute)

    # Idle, not recorded, no collector, a rolling deploy, then a partial minute.
    MetricsDatabase.minute(e, old, at.(0), [@invite, @checkout], [{@invite, :success, 3, 10}])
    MetricsDatabase.minute(e, old, at.(1), [@invite])
    MetricsDatabase.minute(e, old, at.(3), [@invite])
    MetricsDatabase.minute(e, new, at.(3), [@invite, @checkout], [{@checkout, :failed, 2, 10}])

    MetricsDatabase.minute(
      e,
      new,
      at.(4),
      [@invite, @checkout],
      for(
        o <- ~w(accepted invalid rejected cancelled unknown exception)a,
        do: {@invite, o, 1, 10}
      ),
      partial: true
    )

    user = Repo.insert!(%User{email: "history@example.org", superadmin: true})
    %{scope: %Scope{user: user}, t0: t0, at: at}
  end

  defp read(ctx, operation, opts \\ []) do
    Summary.run(
      ctx.scope,
      [operation: operation, start: ctx.t0, end: ctx.at.(5), builds: ~w(old new)] ++ opts
    )
  end

  test "each minute says whether it had no calls, was not recorded or had no collector", ctx do
    assert {:ok, %{operation: @checkout, coverage: :partial} = result} = read(ctx, @checkout)

    assert Enum.map(result.points, & &1.reasons) == [
             [:no_roster],
             [:no_roster, :not_recorded],
             [:no_collector, :no_roster],
             [:no_roster],
             [:no_roster, :partial]
           ]

    assert result.reports["old"].minutes == %{recorded: 1, not_recorded: 2, no_collector: 2}
    assert result.reports["new"].minutes == %{recorded: 2, not_recorded: 0, no_collector: 3}
    assert result.reports["new"].by_outcome == %{"failed" => 2}

    [idle | _] = result.points
    assert idle.reports["old"].attempts == 0
    assert idle.reports["old"].minutes.recorded == 1

    assert [%{reasons: [:no_roster]}, %{reasons: [:no_roster, :not_recorded]} | _] = result.gaps
  end

  test "another operation keeps its own counts and all eight outcomes", ctx do
    assert {:ok, result} = read(ctx, @invite, expected_nodes: ~w(n1 n2))
    assert result.reports["old"].by_outcome == %{"success" => 3}

    assert result.reports["new"].by_outcome ==
             Map.new(~w(accepted invalid rejected cancelled unknown exception), &{&1, 1})

    assert result.reports["new"].failures == 1
    assert result.reports["old"].minutes == %{recorded: 3, not_recorded: 0, no_collector: 2}

    assert Enum.map(result.points, & &1.reasons) == [
             [:missing_node],
             [:missing_node],
             [:missing_node, :no_collector],
             [],
             [:missing_node, :partial]
           ]
  end

  test "comparisons read the requested operation", ctx do
    assert {:ok, %{operation: @checkout, comparison: comparison, reports: reports}} =
             Comparison.run(ctx.scope,
               operation: @checkout,
               mode: :concurrent,
               builds: ~w(old new),
               start: ctx.t0,
               end: ctx.at.(5)
             )

    assert reports["new"].by_outcome == %{"failed" => 2}
    assert comparison.reason == :disabled
  end
end
