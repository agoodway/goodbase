defmodule Mix.Tasks.Goodbase.UnitsTest do
  # Sets GOODBASE_TEST_RESULTS and GOODBASE_TEST_COMMIT, so it runs alone.
  # The catalog is the configured one, so it checks upstream's members units.
  use ExUnit.Case, async: false

  import GoodBase.Features.PluginFixture, only: [with_plugin: 1]

  alias GoodBase.Features.Results
  alias Mix.Tasks.Goodbase.Units

  @commit String.duplicate("b2", 20)

  setup %{tmp_dir: dir} do
    for {key, value} <- [{"GOODBASE_TEST_RESULTS", dir}, {"GOODBASE_TEST_COMMIT", @commit}] do
      previous = System.get_env(key)
      System.put_env(key, value)

      on_exit(fn ->
        if previous, do: System.put_env(key, previous), else: System.delete_env(key)
      end)
    end

    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    :ok
  end

  defp write(dir, partial, results, plugins \\ []),
    do:
      Results.write!(dir, %{
        commit: @commit,
        run_at: ~U[2026-12-26 12:00:00Z],
        partial: partial,
        plugins: plugins,
        results: results
      })

  defp host_passed do
    for unit <- GoodBase.Features.catalog().units,
        {outcome, _} <- unit.outcomes,
        do: %{unit: unit.id, outcome: outcome, status: :passed}
  end

  defp run(args) do
    status =
      try do
        Units.run(args)
      catch
        :exit, {:shutdown, 1} -> 1
      end

    {status, output()}
  end

  defp output(acc \\ []) do
    receive do
      {:mix_shell, _, [line]} -> output([line | acc])
    after
      0 -> acc |> Enum.reverse() |> Enum.join("\n")
    end
  end

  defp outcomes(json, unit) do
    json
    |> Jason.decode!()
    |> Map.fetch!("units")
    |> Enum.find(&(&1["id"] == unit))
    |> Map.fetch!("outcomes")
    |> Map.new(&{&1["outcome"], &1["status"]})
  end

  @tag :tmp_dir
  test "a full run tells failed, skipped and untested outcomes apart", %{tmp_dir: dir} do
    write(dir, false, [
      %{unit: "members.add", outcome: :success, status: :passed, queries: 60, budget: 66},
      %{unit: "members.add", outcome: :invalid, status: :failed},
      %{unit: "members.add", outcome: :rejected, status: :not_run},
      %{unit: "members.remove", outcome: :success, status: :passed, queries: 48, budget: nil}
    ])

    assert {1, json} = run(["--json"])

    assert outcomes(json, "members.add") == %{
             "success" => "passed",
             "invalid" => "failed",
             "rejected" => "skipped"
           }

    assert outcomes(json, "members.remove") == %{
             "success" => "passed",
             "invalid" => "no_test",
             "rejected" => "no_test"
           }

    decoded = Jason.decode!(json)

    assert %{"state" => "full", "run_at" => "2026-12-26T12:00:00Z", "uncommitted" => false} =
             decoded["results"]

    assert %{"unit" => "members.add", "outcome" => "invalid", "status" => "failed"} in decoded[
             "gaps"
           ]

    refute Enum.any?(
             decoded["gaps"],
             &(&1["unit"] == "members.add" and &1["outcome"] == "success")
           )

    assert {1, text} = run([])

    # A product's recipes may add their IDs after upstream's.
    assert text =~
             "members.add: Add a member\n  success   passed  60 of 66 queries  browser: account-users"

    assert text =~ "\n  invalid   failed    browser: account-users"

    assert text =~ "Results: full run at 2026-12-26T12:00:00Z for b2b2b2b"
    assert text =~ "members.add invalid: its test failed"
    assert text =~ "members.add rejected: its test was skipped or excluded"

    assert text =~
             ~s(members.remove rejected: no test. Tag one with @tag unit: "members.remove", outcome: :rejected)

    assert text =~ "members.remove: Remove a member\n  success   passed  48 queries  browser:"
  end

  @tag :tmp_dir
  test "a partial run never claims an outcome has no test", %{tmp_dir: dir} do
    write(dir, true, [%{unit: "members.add", outcome: :success, status: :passed}])

    assert {1, json} = run(["--json"])
    assert outcomes(json, "members.remove")["success"] == "not_run"
    assert outcomes(json, "members.add")["success"] == "passed"
    assert {1, text} = run([])
    assert text =~ "members.remove success: the last run was partial"
  end

  @tag :tmp_dir
  test "with no run for the commit every outcome is not run" do
    assert {1, json} = run(["--json"])
    assert %{"state" => "missing"} = Jason.decode!(json)["results"]
    assert outcomes(json, "members.add") |> Map.values() |> Enum.uniq() == ["not_run"]
    assert {1, text} = run([])
    assert text =~ "No test results for b2b2b2b in"
  end

  @tag :tmp_dir
  test "a commit that isn't a full hash names the fix" do
    System.put_env("GOODBASE_TEST_COMMIT", "HEAD")
    assert {:error, message} = Units.target()
    assert message =~ "GOODBASE_TEST_COMMIT is \"HEAD\". Set it to a full lowercase hash"
    assert {1, json} = run(["--json"])
    assert %{"state" => "unavailable", "reason" => ^message} = Jason.decode!(json)["results"]
  end

  @tag :tmp_dir
  test "passes when every outcome has a passing test", %{tmp_dir: dir} do
    results =
      for unit <- GoodBase.Features.catalog().units,
          {outcome, _} <- unit.outcomes,
          do: %{unit: unit.id, outcome: outcome, status: :passed}

    write(dir, false, results)
    assert {:ok, json} = run(["--json"])
    assert {:ok, text} = run([])
    assert text =~ "Every outcome has a passing test."

    # Outcomes without a browser step are listed but never fail.
    for %{"unit" => unit, "outcome" => outcome} <- Jason.decode!(json)["no_browser_step"],
        do: assert(text =~ "\n  #{unit} #{outcome}")
  end

  @tag :tmp_dir
  test "--json gives the browser recipes with a step for each outcome" do
    assert {1, json} = run(["--json"])
    report = Jason.decode!(json)
    add = Enum.find(report["units"], &(&1["id"] == "members.add"))
    steps = Map.new(add["outcomes"], &{&1["outcome"], &1["recipes"]})

    # A product's recipes may add steps, but upstream's are always there.
    assert "account-users" in steps["success"]
    assert "account-users" in steps["invalid"]

    without =
      for unit <- report["units"],
          o <- unit["outcomes"],
          o["recipes"] == [],
          do: %{"unit" => unit["id"], "outcome" => o["outcome"]}

    assert report["no_browser_step"] == without
    refute %{"unit" => "members.add", "outcome" => "success"} in without

    assert %{"path" => ".claude/skills/verify-goodbase/features/account-users.md", "app" => nil} =
             Enum.find(report["recipes"], &(&1["id"] == "account-users"))
  end

  @tag :tmp_dir
  test "a dependency plugin's gaps are listed under it and never fail the product's check",
       %{tmp_dir: dir} do
    write(dir, false, host_passed(), [%{id: "acme.units", state: :none}])

    with_plugin(fn ->
      assert {:ok, text} = run([])
      assert text =~ "acme.units.send: Send an invoice (plugin acme.units)"
      assert text =~ "Every outcome has a passing test."

      assert text =~
               "Plugin acme.units: 2 outcomes have no passing test. Only the plugin can fix them, so this check still passes. acme.units ships no test results"

      assert {:ok, json} = run(["--json"])
      report = Jason.decode!(json)
      assert report["gaps"] == []

      assert [%{"plugin" => "acme.units", "unit" => "acme.units.send", "status" => "no_test"}, _] =
               report["plugin_gaps"]

      assert [%{"id" => "acme.units", "app" => "acme_units", "results" => "none"}] =
               report["plugins"]

      assert %{"plugin" => "acme.units"} =
               Enum.find(report["units"], &(&1["id"] == "acme.units.send"))

      assert %{"plugin" => nil} = Enum.find(report["units"], &(&1["id"] == "members.add"))

      # Passed by the plugin's own tests, on the Goodbase commit they ran against.
      tested = String.duplicate("e5", 20)

      write(
        dir,
        false,
        host_passed() ++
          [
            %{
              unit: "acme.units.send",
              outcome: :success,
              status: :passed,
              queries: 8,
              budget: 10,
              plugin: "acme.units",
              goodbase_commit: tested
            },
            %{
              unit: "acme.units.send",
              outcome: :rejected,
              status: :failed,
              queries: 3,
              budget: 10,
              plugin: "acme.units",
              goodbase_commit: tested
            }
          ],
        [%{id: "acme.units", state: :matched, goodbase_commit: tested}]
      )

      assert {:ok, text} = run([])
      assert text =~ "\n  success   passed  by acme.units on Goodbase e5e5e5e  8 of 10 queries"
      assert text =~ "acme.units's own tests, run on Goodbase e5e5e5e, don't pass these"
      assert {:ok, json} = run(["--json"])

      assert %{"status" => "passed", "plugin" => "acme.units", "goodbase_commit" => ^tested} =
               json
               |> Jason.decode!()
               |> Map.fetch!("units")
               |> Enum.find(&(&1["id"] == "acme.units.send"))
               |> Map.fetch!("outcomes")
               |> hd()
    end)
  end

  @tag :tmp_dir
  test "a plugin's gap fails the check in its own CI, or when the product's own test of it failed",
       %{tmp_dir: dir} do
    with_plugin(fn ->
      write(dir, false, host_passed(), [%{id: "acme.units", state: :in_umbrella}])
      assert {1, text} = run([])
      assert text =~ "2 outcomes have no passing test:\n  acme.units.send success: no test."
      refute text =~ "Plugin acme.units:"

      own = %{unit: "acme.units.send", outcome: :success, status: :failed}
      write(dir, false, [own | host_passed()], [%{id: "acme.units", state: :none}])
      assert {1, text} = run([])
      assert text =~ "1 outcome has no passing test:\n  acme.units.send success: its test failed"
      assert text =~ "Plugin acme.units: 1 outcome has no passing test."
    end)
  end
end
