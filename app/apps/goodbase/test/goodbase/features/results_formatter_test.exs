defmodule GoodBase.Features.ResultsFormatterTest do
  # Drives the formatter with ExUnit's events for stand-in suites. Its output
  # goes to stderr, which is captured globally, so this file runs alone.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias GoodBase.Features.{Results, ResultsFormatter}

  @commit String.duplicate("a1", 20)
  @file_a "/apps/a/test/a_test.exs"
  @file_b "/apps/b/test/b_test.exs"

  setup %{tmp_dir: dir} = ctx do
    opts = [
      run: {__MODULE__, ctx.test},
      target: fn -> {:ok, %{dir: dir, commit: @commit, uncommitted?: false}} end,
      expected_apps: fn -> MapSet.new([:a, :b]) end,
      shipped: fn -> {[], []} end,
      publish: fn -> :ok end
    ]

    on_exit(fn -> :persistent_term.erase({__MODULE__, ctx.test}) end)

    # The table run_unit records into, in case this run has no ResultsFormatter.
    if :ets.whereis(ResultsFormatter) == :undefined,
      do: :ets.new(ResultsFormatter, [:named_table, :public, :set])

    %{opts: opts, dir: dir}
  end

  defp test_case(name, file, tags, state \\ nil) do
    %ExUnit.Test{
      name: name,
      module: __MODULE__.Fake,
      state: state,
      tags: Map.merge(%{file: file, line: 7}, Map.new(tags))
    }
  end

  defp checked(test, queries, budget) do
    ResultsFormatter.record(%{module: test.module, test: test.name}, queries, budget)
    test
  end

  # Runs one suite of `app` that loads all its test files, `files`, unless
  # `opts` overrides `:loaded_files`. Returns its output.
  defp suite(opts, app, files, tests, started \\ []) do
    opts =
      opts ++
        [app: app, expected_files: fn -> MapSet.new(files) end, loaded_files: fn -> files end]

    {{_, out}, err} = with_io(:stderr, fn -> with_io(fn -> events(opts, tests, started) end) end)
    %{out: out, err: err}
  end

  defp events(opts, tests, started) do
    {:ok, pid} = GenServer.start(ResultsFormatter, [{ResultsFormatter, opts}])
    GenServer.cast(pid, {:suite_started, started})
    for test <- tests, do: GenServer.cast(pid, {:test_finished, test})
    GenServer.cast(pid, {:suite_finished, %{}})
    GenServer.stop(pid)
  end

  defp read(dir), do: Results.read(dir, @commit)

  @tag :tmp_dir
  test "combines suites and is full only after every app ran", %{opts: opts, dir: dir} do
    a = checked(test_case(:"test a", @file_a, unit: "orders.checkout", outcome: :success), 9, 11)
    suite(opts, :a, [@file_a], [a])

    assert {:ok, %{partial: true, results: [%{unit: "orders.checkout"}]}} = read(dir)

    b = checked(test_case(:"test b", @file_b, unit: "orders.refund", outcome: :invalid), 3, nil)
    suite(opts, :b, [@file_b], [b])

    assert {:ok, %{partial: false, results: results}} = read(dir)

    assert Enum.sort_by(results, & &1.unit) == [
             %{
               unit: "orders.checkout",
               outcome: :success,
               status: :passed,
               queries: 9,
               budget: 11,
               plugin: nil,
               goodbase_commit: nil
             },
             %{
               unit: "orders.refund",
               outcome: :invalid,
               status: :passed,
               queries: 3,
               budget: nil,
               plugin: nil,
               goodbase_commit: nil
             }
           ]
  end

  @tag :tmp_dir
  test "adds plugins' shipped results, after this run's own, and the apps that ran in full",
       %{opts: opts, dir: dir} do
    plugin = String.duplicate("e5", 20)

    result = fn outcome ->
      %{
        unit: "acme.orders.checkout",
        outcome: outcome,
        status: :passed,
        queries: 8,
        budget: 10,
        plugin: "acme",
        goodbase_commit: plugin
      }
    end

    shipped = fn ->
      {[%{id: "acme", state: :matched, goodbase_commit: plugin}],
       [result.(:success), result.(:invalid)]}
    end

    own =
      test_case(:own, @file_a, [unit: "acme.orders.checkout", outcome: :success], {:failed, []})
      |> checked(20, 10)

    # Suite a sets plugins aside; b sees them.
    suite(opts, :a, [@file_a], [own])

    opts = Keyword.merge(opts, shipped: shipped, loaded_files: fn -> [] end)
    suite(opts, :b, [@file_b], [])

    assert {:ok, run} = read(dir)
    assert run.apps == ["a"]
    assert [%{id: "acme", state: :matched}] = run.plugins

    assert Map.new(run.results, &{&1.outcome, {&1.status, &1.plugin}}) == %{
             success: {:failed, nil},
             invalid: {:passed, "acme"}
           }
  end

  @tag :tmp_dir
  test "records failed, skipped and unchecked tests differently and ignores untagged ones",
       %{opts: opts, dir: dir} do
    tag = fn outcome -> [unit: "orders.checkout", outcome: outcome] end

    tests = [
      test_case(:failed, @file_a, tag.(:success), {:failed, []}) |> checked(4, 10),
      test_case(:skipped, @file_a, tag.(:invalid), {:skipped, "later"}),
      test_case(:excluded, @file_a, tag.(:rejected), {:excluded, "--only"}),
      test_case(:unchecked, @file_a, tag.(:accepted)),
      test_case(:fault, @file_a, tag.(:failed)),
      test_case(:untagged, @file_a, [])
    ]

    %{err: stderr} = suite(opts, :a, [@file_a], tests)

    assert {:ok, %{results: results}} = read(dir)

    assert Map.new(results, &{&1.outcome, &1.status}) == %{
             success: :failed,
             invalid: :not_run,
             rejected: :not_run,
             accepted: :failed
           }

    assert stderr =~ "a_test.exs:7: tagged with a unit and outcome but never called run_unit"
  end

  @tag :tmp_dir
  test "a filtered or incomplete run stays partial and never replaces the full run",
       %{opts: opts, dir: dir} do
    full = test_case(:full, @file_a, unit: "orders.checkout", outcome: :success) |> checked(1, 2)
    suite(opts, :a, [@file_a], [full])
    suite(opts, :b, [], [])
    assert {:ok, %{partial: false, results: [%{status: :passed}]}} = read(dir)

    later = {__MODULE__, :later}
    on_exit(fn -> :persistent_term.erase(later) end)
    opts = Keyword.put(opts, :run, later)

    broken =
      test_case(:full, @file_a, [unit: "orders.checkout", outcome: :success], {:failed, []})

    suite(opts, :a, [@file_a], [broken], exclude: [:test])
    # b's only test file was never loaded, as when a path or --stale picks others.
    suite(Keyword.put(opts, :loaded_files, fn -> [] end), :b, [@file_b], [])

    assert {:ok, %{partial: false, results: [%{status: :passed}]}} = read(dir)
    assert File.exists?(Path.join(dir, @commit <> ".partial.json"))
  end

  @tag :tmp_dir
  test "a run on uncommitted code replaces the last one there", %{opts: opts, dir: dir} do
    Results.write!(dir, %{
      commit: @commit,
      run_at: DateTime.utc_now(),
      partial: false,
      results: []
    })

    opts =
      Keyword.put(opts, :target, fn -> {:ok, %{dir: dir, commit: @commit, uncommitted?: true}} end)

    test = test_case(:t, @file_a, unit: "orders.checkout", outcome: :success) |> checked(1, 2)

    suite(opts, :a, [@file_a], [test])

    assert {:ok, %{partial: true, results: [%{status: :passed}]}} = read(dir)
  end

  @tag :tmp_dir
  test "says once why it wrote nothing", %{opts: opts} do
    opts = Keyword.put(opts, :target, fn -> {:error, "git is not installed"} end)

    assert suite(opts, :a, [@file_a], []).out ==
             "Unit results not written: git is not installed\n"

    assert suite(opts, :b, [@file_b], []).out == ""
  end
end
