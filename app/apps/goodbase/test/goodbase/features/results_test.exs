defmodule GoodBase.Features.ResultsTest do
  use ExUnit.Case, async: true

  alias GoodBase.Features.Results

  @commit String.duplicate("a1", 20)
  @other String.duplicate("b2", 20)

  @moduletag :tmp_dir

  defp run(overrides \\ %{}) do
    Map.merge(
      %{
        commit: @commit,
        run_at: ~U[2026-12-26 12:00:00.123Z],
        partial: false,
        results: [
          %{unit: "members.add", outcome: :success, status: :passed, queries: 9, budget: 15},
          %{unit: "members.add", outcome: :rejected, status: :failed, queries: 3, budget: 2}
        ]
      },
      overrides
    )
  end

  defp own(result), do: Map.merge(result, %{plugin: nil, goodbase_commit: nil})

  test "reads back what it wrote, for that commit only", %{tmp_dir: dir} do
    Results.write!(dir, run())
    assert {:ok, run} = Results.read(dir, @commit)
    assert run.commit == @commit
    assert run.run_at == ~U[2026-12-26 12:00:00Z]
    refute run.partial

    assert own(%{unit: "members.add", outcome: :success, status: :passed, queries: 9, budget: 15}) in run.results

    assert own(%{unit: "members.add", outcome: :rejected, status: :failed, queries: 3, budget: 2}) in run.results

    assert {:error, :missing} = Results.read(dir, @other)
    assert {:error, :missing} = Results.read(dir, String.slice(@commit, 0, 7))
    assert {:error, :missing} = Results.read(dir, nil)
  end

  test "an outcome without a result is never a pass, and says why", %{tmp_dir: dir} do
    skipped = %{unit: "members.add", outcome: :accepted, status: :not_run}
    Results.write!(dir, run(%{results: [skipped | run().results]}))
    {:ok, run} = Results.read(dir, @commit)

    assert Results.outcome(run, "members.add", :success) ==
             %{status: :passed, queries: 9, budget: 15, plugin: nil, goodbase_commit: nil}

    assert %{status: :failed} = Results.outcome(run, "members.add", :rejected)
    assert %{status: :skipped} = Results.outcome(run, "members.add", :accepted)
    assert %{status: :no_test} = Results.outcome(run, "members.add", :invalid)
    assert %{status: :not_run} = Results.outcome(%{run | partial: true}, "members.add", :invalid)
    assert %{status: :not_run} = Results.outcome(nil, "members.add", :success)
  end

  test "a partial run never replaces or counts as a full one", %{tmp_dir: dir} do
    Results.write!(dir, run(%{partial: true, results: []}))
    assert {:ok, %{partial: true}} = Results.read(dir, @commit)

    Results.write!(dir, run())
    Results.write!(dir, run(%{partial: true, results: []}))
    assert {:ok, %{partial: false} = full} = Results.read(dir, @commit)
    assert %{status: :passed} = Results.outcome(full, "members.add", :success)
  end

  test "results for one unit outcome combine, failure first", %{tmp_dir: dir} do
    results = [
      %{unit: "members.add", outcome: :success, status: :passed, queries: 4, budget: 15},
      %{unit: "members.add", outcome: :success, status: :failed, queries: 20, budget: 15},
      %{unit: "members.add", outcome: :success, status: :passed, queries: 12, budget: 15},
      %{unit: "members.add", outcome: :invalid, status: :passed, queries: 4, budget: 15},
      %{unit: "members.add", outcome: :invalid, status: :passed, queries: 7, budget: 15},
      %{unit: "members.add", outcome: :invalid, status: :not_run}
    ]

    Results.write!(dir, run(%{results: results}))
    {:ok, run} = Results.read(dir, @commit)

    assert Enum.sort(run.results) ==
             Enum.sort([
               own(%{
                 unit: "members.add",
                 outcome: :success,
                 status: :failed,
                 queries: 20,
                 budget: 15
               }),
               own(%{
                 unit: "members.add",
                 outcome: :invalid,
                 status: :passed,
                 queries: 7,
                 budget: 15
               })
             ])
  end

  test "the writer rejects short hashes, faults and bad counts", %{tmp_dir: dir} do
    assert_raise ArgumentError, ~r/full lowercase hash/, fn ->
      Results.write!(dir, run(%{commit: "a1b2c3d"}))
    end

    for bad <- [
          %{unit: "members.add", outcome: :failed, status: :passed},
          %{unit: "members.add", outcome: :success, status: :passed, queries: -1},
          %{unit: "members.add", outcome: :success, status: :ok}
        ] do
      assert_raise ArgumentError, fn -> Results.write!(dir, run(%{results: [bad]})) end
    end

    assert File.ls!(dir) == []
  end

  test "a corrupt or mislabeled file is invalid, not a pass", %{tmp_dir: dir} do
    path = Results.write!(dir, run())
    body = path |> File.read!() |> Jason.decode!()

    File.write!(path, Jason.encode!(Map.put(body, "commit", @other)))
    assert {:error, {:invalid, _}} = Results.read(dir, @commit)

    File.write!(path, Jason.encode!(put_in(body, ["results", Access.at(0), "status"], "skipped")))
    assert {:error, {:invalid, _}} = Results.read(dir, @commit)

    File.write!(path, Jason.encode!(Map.put(body, "run_at", 5)))
    assert {:error, {:invalid, _}} = Results.read(dir, @commit)

    File.write!(path, "{")
    assert {:error, {:invalid, _}} = Results.read(dir, @commit)
  end

  test "a release reads its deployed commit's results and never raises", %{tmp_dir: root} do
    dir = Path.join(root, "unit_results")
    env = %{"RELEASE_ROOT" => root, "GOODBASE_DEPLOY_REVISION" => @commit <> "\n"}

    assert Results.deployed(%{"RELEASE_ROOT" => root}) == {:error, :no_revision}
    assert Results.deployed(%{env | "GOODBASE_DEPLOY_REVISION" => " "}) == {:error, :no_revision}
    assert Results.deployed(Map.delete(env, "RELEASE_ROOT")) == {:error, {:missing, @commit}}
    assert Results.deployed(env) == {:error, {:missing, @commit}}

    Results.write!(dir, run(%{commit: @other}))
    assert Results.deployed(env) == {:error, {:missing, @commit}}

    Results.write!(dir, run(%{partial: true}))
    assert {:ok, %{commit: @commit, partial: true}} = Results.deployed(env)

    path = Results.write!(dir, run())
    assert {:ok, %{commit: @commit, partial: false}} = Results.deployed(env)

    File.write!(path, "[]")
    assert Results.deployed(env) == {:error, {:invalid, @commit}}
  end
end
