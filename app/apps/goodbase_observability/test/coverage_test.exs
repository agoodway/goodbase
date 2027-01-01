defmodule GoodBase.Observability.CoverageTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Features
  alias GoodBase.Observability
  alias GoodBase.Observability.{Counts, Coverage, MetricsDatabase, Summary}

  @invite {"members.invite", 1}

  # Name, expected_nodes, the node of each collector, and the answers both reports give.
  @minutes [
    {"no expected nodes", nil, ~w(n1 n2),
     %{recorded: true, complete: :unknown, comparable: false}},
    {"all nodes", ~w(n1 n2), ~w(n1 n2), %{recorded: true, complete: true, comparable: true}},
    {"a missing node", ~w(n1 n2 n3), ~w(n1 n2),
     %{recorded: true, complete: false, comparable: false}},
    {"an unexpected node", ~w(n1), ~w(n1 n2),
     %{recorded: true, complete: true, comparable: false}},
    {"a duplicate collector", ~w(n1 n2), ~w(n1 n2 n1),
     %{recorded: true, complete: true, comparable: false}}
  ]

  test "both reports answer recorded, complete and comparable alike for the same minutes" do
    Features.publish!(sources: [{"goodbase_web", GoodBaseWeb.Features.Members}], strict: true)
    on_exit(fn -> Features.publish!() end)
    %{epoch: epoch} = MetricsDatabase.start!()
    user = Repo.insert!(%User{email: "coverage@example.org", superadmin: true})
    config = Application.fetch_env!(:goodbase_observability, Observability)
    on_exit(fn -> Application.put_env(:goodbase_observability, Observability, config) end)
    t0 = DateTime.add(MetricsDatabase.current_minute(), -10, :minute)
    stop = DateTime.add(t0, 3, :minute)

    for {name, roster, nodes, answers} <- @minutes do
      MetricsDatabase.reset!()

      for node <- nodes do
        collector = MetricsDatabase.collector(epoch, "b1", node)

        for i <- 0..2 do
          at = DateTime.add(t0, i, :minute)
          MetricsDatabase.minute(epoch, collector, at, [@invite], [{@invite, :success, 1, 10}])
        end
      end

      env = Keyword.put(config, :expected_nodes, roster)
      Application.put_env(:goodbase_observability, Observability, env)
      window = %{from: t0, to: stop, bucket_seconds: 60}
      assert {:ok, %{@invite => counts}} = Counts.counts([@invite], window)

      assert {:ok, summary} =
               Summary.run(%Scope{user: user},
                 operation: @invite,
                 start: t0,
                 end: stop,
                 builds: ["b1"],
                 expected_nodes: roster
               )

      assert {name, counts.answers} == {name, answers}
      assert {name, summary.answers} == {name, answers}
    end
  end

  test "adjacent gaps merge across point boundaries but not across healthy minutes" do
    codes = ["", "loss", "loss", "", "loss", "no_roster,restore"]

    assert Coverage.intervals(~U[2026-01-01 00:58:00Z], codes) == [
             %{start: ~U[2026-01-01 00:59:00Z], end: ~U[2026-01-01 01:01:00Z], reasons: [:loss]},
             %{start: ~U[2026-01-01 01:02:00Z], end: ~U[2026-01-01 01:03:00Z], reasons: [:loss]},
             %{
               start: ~U[2026-01-01 01:03:00Z],
               end: ~U[2026-01-01 01:04:00Z],
               reasons: [:no_roster, :restore]
             }
           ]

    assert Coverage.point(Coverage.reasons(codes)) == :partial
    assert Coverage.point(Coverage.reasons(["no_roster", "no_roster"])) == :unknown
    assert Coverage.point(Coverage.reasons(["", ""])) == :complete
  end

  test "a minute nobody recorded is missing, not uncertain, even without a roster" do
    assert Coverage.point(Coverage.reasons(["no_roster,not_recorded"])) == :partial
    assert Coverage.point(Coverage.reasons(["no_collector,no_roster"])) == :partial
  end

  test "a single damaged minute takes precedence over uncertainty" do
    assert Coverage.combine([:complete, :unknown, :partial]) == :partial
    assert Coverage.combine([:complete, :unknown]) == :unknown
    assert Coverage.combine([]) == :unknown
  end

  test "missing evidence makes a window incomplete, doubt only makes it incomparable" do
    assert Coverage.answers(false, [:no_collector, :no_roster]) ==
             %{recorded: false, complete: false, comparable: false}

    assert Coverage.answers(true, [:no_roster, :overlap]).complete == :unknown
    assert Coverage.bounds([:no_roster]) == :complete
    assert Coverage.bounds([:missing_node]) == :partial
    assert Coverage.bounds([:loss, :unexpected_node]) == :unknown
  end
end
