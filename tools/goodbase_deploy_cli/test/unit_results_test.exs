defmodule GoodBase.Deploy.UnitResultsTest do
  use ExUnit.Case, async: true
  alias GoodBase.Deploy.UnitResults

  @moduletag :tmp_dir
  @rev String.duplicate("a1", 20)
  @other String.duplicate("b2", 20)

  defp run(commit, partial),
    do:
      JSON.encode!(%{
        format: 1,
        commit: commit,
        run_at: "2026-12-26T12:00:00Z",
        partial: partial,
        results: [%{unit: "members.add", outcome: "success", status: "passed"}]
      })

  defp setup_dirs(dir, files) do
    app = Path.join(dir, "app")
    source = Path.join(dir, "results")
    File.mkdir_p!(source)
    for {name, body} <- files, do: File.write!(Path.join(source, name), body)
    %{app: app, source: source, dirty: false}
  end

  # What the build would copy into the release while the deploy runs.
  defp staged(app) do
    dir = Path.join(app, "rel/overlays/unit_results")

    for name <- File.ls!(dir) |> Enum.sort(),
        into: %{},
        do: {name, File.read!(Path.join(dir, name))}
  rescue
    File.Error -> %{}
  end

  test "ships only the commit's full run, byte for byte, and removes it afterwards", %{
    tmp_dir: dir
  } do
    full = run(@rev, false)

    results =
      setup_dirs(dir, [
        {@rev <> ".json", full},
        {@rev <> ".partial.json", run(@rev, true)},
        {@other <> ".json", run(@other, false)}
      ])

    stale = Path.join(results.app, "rel/overlays/unit_results")
    File.mkdir_p!(stale)
    File.write!(Path.join(stale, @other <> ".json"), run(@other, false))

    assert {seen, %{included: true, file: "unit_results/" <> name}} =
             UnitResults.with_staged(results, @rev, fn -> staged(results.app) end)

    assert name == @rev <> ".json"
    assert seen == %{(@rev <> ".json") => full}
    assert staged(results.app) == %{}
  end

  test "ships nothing for a partial run, another commit's file or a changed app/", %{
    tmp_dir: dir
  } do
    cases = [
      {[{@rev <> ".partial.json", run(@rev, true)}], false, "only a partial test run of a1a1a1a"},
      {[{@other <> ".json", run(@other, false)}], false, "no test run of a1a1a1a"},
      {[{@rev <> ".json", run(@other, false)}], false, "is not a full test run of a1a1a1a"},
      {[{@rev <> ".json", run(@rev, true)}], false, "is not a full test run"},
      {[{@rev <> ".json", "not json"}], false, "is not a full test run"},
      {[{@rev <> ".json", run(@rev, false)}], true, "app/ has uncommitted changes"}
    ]

    for {{files, dirty, reason}, i} <- Enum.with_index(cases) do
      results = %{setup_dirs(Path.join(dir, "#{i}"), files) | dirty: dirty}

      assert {%{}, %{included: false, reason: why}} =
               UnitResults.with_staged(results, @rev, fn -> staged(results.app) end)

      assert why =~ reason
    end
  end

  test "removes the staged file when the deploy raises", %{tmp_dir: dir} do
    results = setup_dirs(dir, [{@rev <> ".json", run(@rev, false)}])

    assert_raise RuntimeError, fn ->
      UnitResults.with_staged(results, @rev, fn -> raise "build failed" end)
    end

    assert staged(results.app) == %{}
  end
end
