defmodule GoodBase.Observability.SummaryTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Observability
  alias GoodBase.Observability.{Comparison, MetricsDatabase, Summary}
  alias GoodBase.Observability.Repo, as: MetricsRepo
  alias GoodBase.TestEnv

  @invite {"members.invite", 1}

  setup do
    TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled: false)
    admin = Repo.insert!(%User{email: "summary@example.org", superadmin: true})
    %{scope: %Scope{user: admin}}
  end

  test "comparisons require current authorization, two builds and a valid mode", %{scope: scope} do
    opts = [operation: @invite, builds: ~w(old new), mode: :concurrent]
    assert {:error, :unauthorized} = Comparison.run(nil, opts)
    assert {:error, :invalid_options} = Summary.run(scope, opts)

    for invalid <- [
          [builds: ~w(old new)],
          [builds: ["old"], mode: :concurrent],
          [builds: ~w(old old), mode: :concurrent],
          [builds: ~w(old new), mode: :before_after],
          [builds: ~w(old new), mode: :other],
          [boundary: ~U[2020-01-01 00:00:00Z]] ++ opts
        ] do
      assert {:error, :invalid_options} =
               Comparison.run(scope, Keyword.put(invalid, :operation, @invite))
    end

    assert {:ok, %{comparison: %{reason: :disabled, left: nil, right: nil}}} =
             Comparison.run(scope, opts)
  end

  test "before/after validates the exact UTC midpoint and preserves unavailable status", %{
    scope: scope
  } do
    TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled: true)
    TestEnv.put_env_on_exit(:goodbase_web, GoodBaseWeb.Telemetry, enabled: true)

    opts = [
      operation: @invite,
      start: ~U[2020-01-01 00:00:00Z],
      end: ~U[2020-01-01 00:04:00Z],
      builds: ~w(old new),
      mode: :before_after
    ]

    for boundary <- [~U[2020-01-01 00:01:00Z], ~U[2020-01-01 00:02:00.001Z], nil] do
      assert {:error, :invalid_options} = Comparison.run(scope, [boundary: boundary] ++ opts)
    end

    assert {:ok, %{comparison: %{reason: :unavailable, failure_delta: nil, p95_delta_us: nil}}} =
             Comparison.run(scope, [boundary: ~U[2020-01-01 00:02:00Z]] ++ opts)
  end

  test "rejects impersonation, a non-admin and a demoted admin with a stale scope", %{
    scope: scope
  } do
    opts = [operation: @invite]
    assert {:error, :unauthorized} = Summary.run(nil, opts)
    assert {:error, :unauthorized} = Summary.run(%{scope | impersonator: %{}}, opts)
    assert {:ok, _} = Summary.run(scope, opts)
    user = Repo.update!(change(scope.user, superadmin: false))
    assert {:error, :unauthorized} = Summary.run(%Scope{user: user}, opts)
    assert {:error, :unauthorized} = Summary.run(scope, builds: [])
  end

  test "refuses a host transaction before authorization and leaves it usable", %{scope: scope} do
    assert {:ok, :usable} =
             Repo.transact(fn ->
               assert {:error, :nested_transaction} = Summary.run(nil, operation: @invite)
               assert {:error, :nested_transaction} = Summary.run(scope, operation: @invite)
               assert Repo.get!(User, scope.user.id).superadmin
               {:ok, :usable}
             end)
  end

  test "reports :busy at once while another connection holds the report lock", %{scope: scope} do
    MetricsDatabase.start!()
    owner = self()

    holder =
      Task.async(fn ->
        MetricsRepo.transact(fn ->
          MetricsRepo.query!(
            "SELECT pg_advisory_xact_lock(hashtextextended('goodbase_observability:report', 0))"
          )

          send(owner, :held)
          receive do: (:release -> {:ok, :released})
        end)
      end)

    assert_receive :held, 5_000
    {elapsed, result} = :timer.tc(fn -> Summary.run(scope, operation: @invite) end, :millisecond)
    assert result == {:error, :busy}
    assert elapsed < 1_000
    send(holder.pid, :release)
    assert {:ok, :released} = Task.await(holder)
    assert {:ok, %{reports: %{}}} = Summary.run(scope, operation: @invite)
  end

  describe "comparisons of stored minutes" do
    setup %{scope: scope} do
      %{epoch: epoch} = MetricsDatabase.start!()
      MetricsDatabase.reset!()
      config = Application.fetch_env!(:goodbase_observability, Observability)
      enabled = Keyword.put(config, :enabled, true)
      TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled)
      TestEnv.put_env_on_exit(:goodbase_web, GoodBaseWeb.Telemetry, enabled: true)

      ids =
        for build <- ~w(old new), node <- ~w(n1 n2), into: %{} do
          {{build, node}, MetricsDatabase.collector(epoch, build, node)}
        end

      current = MetricsDatabase.current_minute()
      at = &DateTime.add(current, &1 - 30, :minute)

      write = fn i, {build, node}, calls, opts ->
        calls = for {outcome, count, bin} <- calls, do: {@invite, outcome, count, bin}
        MetricsDatabase.minute(epoch, ids[{build, node}], at.(i), [@invite], calls, opts)
      end

      compare = fn first, last, opts ->
        defaults = [
          operation: @invite,
          mode: :concurrent,
          builds: ~w(old new),
          expected_nodes: ~w(n1 n2),
          start: at.(first),
          end: at.(last)
        ]

        assert {:ok, result} = Comparison.run(scope, Keyword.merge(defaults, opts))
        result
      end

      %{at: at, write: write, compare: compare}
    end

    test "each reason withholds only the deltas it makes unreliable", ctx do
      old = [{:success, 100, 10}]
      new = [{:success, 100, 30}, {:failed, 25, 10}]

      for {{calls, opts}, i} <-
            Enum.with_index([
              {new, []},
              {[], []},
              {[{:success, 99, 30}], []},
              {[{:exception, 100, 30}], []},
              {[{:success, 100, 60}, {:failed, 25, 10}], []},
              {new ++ [{:unknown, 1, 0}], []},
              {new, [partial: true]}
            ]) do
        ctx.write.(i, {"old", "n1"}, old, [])
        ctx.write.(i, {"new", "n2"}, calls, opts)
      end

      assert %{reason: :stale, failure_delta: nil} = ctx.compare.(0, 1, []).comparison
      ctx.write.(29, {"old", "n1"}, [], [])

      # Bins 10 and 30 end at 1,000 and 100,000 microseconds.
      for {i, opts, reason, minutes, failure_delta, p95_delta} <- [
            {0, [], nil, 1, 0.2, 99_000},
            {0, [builds: ~w(unknown new)], :unknown_build, 0, nil, nil},
            {0, [expected_nodes: nil], :unknown_coverage, 0, nil, nil},
            {0, [expected_nodes: ~w(n1 n2 n3)], :partial_coverage, 0, nil, nil},
            {1, [], :no_overlap, 0, nil, nil},
            {2, [], :low_volume, 1, nil, nil},
            {3, [], :low_timed_volume, 1, 1.0, nil},
            {4, [], :p95_overflow, 1, 0.2, nil},
            {5, [], :unknown_outcome, 1, nil, nil},
            {6, [], :partial_coverage, 0, nil, nil}
          ] do
        comparison = ctx.compare.(i, i + 1, opts).comparison

        assert {i, opts, comparison.reason, comparison.minutes} == {i, opts, reason, minutes}
        assert {i, comparison.failure_delta} == {i, failure_delta}
        assert {i, comparison.p95_delta_us} == {i, p95_delta}
      end
    end

    test "before/after allows partial minutes only next to the boundary", ctx do
      # Two six-minute rollouts. The first is partial on both sides of its
      # boundary, the second for the two minutes after it.
      for {first, partial} <- [{0, [2, 3]}, {6, [3, 4]}], i <- 0..5, node <- ~w(n1 n2) do
        build = if i < 3, do: "old", else: "new"
        calls = if node == "n1", do: [{:success, 100, 10 + 10 * div(i, 3)}], else: []
        ctx.write.(first + i, {build, node}, calls, partial: i in partial)
      end

      ctx.write.(29, {"old", "n1"}, [], [])
      rollout = &ctx.compare.(&1, &1 + 6, mode: :before_after, boundary: ctx.at.(&1 + 3))

      assert %{coverage: :partial, comparison: matched} = rollout.(0)
      assert %{reason: nil, minutes: 2, failure_delta: +0.0, p95_delta_us: 9_000} = matched
      assert %{reason: :partial_coverage, failure_delta: nil} = rollout.(6).comparison
    end
  end

  test "disabled and unavailable never present missing storage as zero traffic", %{scope: scope} do
    assert {:ok, %{service: :disabled, coverage: :unknown, reports: nil} = result} =
             Summary.run(scope, operation: @invite)

    assert result.operation == @invite
    assert result.builds == [GoodBase.Instrumentation.build_id()]
    assert result.end == Summary.settled()
    assert DateTime.diff(result.end, result.start) == 3600
    assert result.point_minutes == 1
    TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled: true)
    TestEnv.put_env_on_exit(:goodbase_web, GoodBaseWeb.Telemetry, enabled: true)

    assert {:ok, %{service: :unavailable, points: [], retention: nil}} =
             Summary.run(scope, operation: @invite)
  end

  test "accepts only catalog operations, settled windows, build labels and independent rosters",
       %{scope: scope} do
    stop = Summary.settled()

    for opts <- [
          [operation: nil],
          [operation: "members.invite"],
          [operation: {"members.invite", 2}],
          [operation: {"orders.unknown", 1}],
          [end: DateTime.add(stop, 1, :minute)],
          [start: stop],
          [start: DateTime.add(stop, -10_081, :minute)],
          [start: DateTime.add(stop, -1)],
          [builds: []],
          [builds: ~w(a b c)],
          [builds: ~w(a a)],
          [builds: [" bad"]],
          [builds: [String.duplicate("a", 129)]],
          [expected_nodes: []],
          [expected_nodes: ["unknown"]],
          [expected_nodes: ~w(a a)],
          [revision: 2]
        ] do
      assert {:error, :invalid_options} =
               Summary.run(scope, Keyword.merge([operation: @invite, end: stop], opts))
    end

    assert {:error, :invalid_options} =
             Summary.run(scope, operation: @invite, end: ~U[2100-01-01 00:00:00Z])

    for {minutes, width} <- [{360, 1}, {361, 15}, {2880, 15}, {2881, 60}, {10_080, 60}] do
      assert {:ok, %{point_minutes: ^width}} =
               Summary.run(scope,
                 operation: @invite,
                 start: DateTime.add(stop, -minutes, :minute),
                 end: stop,
                 builds: ~w(old new)
               )
    end
  end
end
