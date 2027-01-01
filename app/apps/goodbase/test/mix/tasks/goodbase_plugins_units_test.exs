defmodule Mix.Tasks.Goodbase.Plugins.UnitsTest do
  # Sets GOODBASE_TEST_RESULTS and GOODBASE_TEST_COMMIT, so it runs alone.
  # Writing and checking a plugin's file needs the plugin in apps/, which
  # the plugin's own CI proves; these cover the refusals before that.
  use ExUnit.Case, async: false

  import GoodBase.Features.PluginFixture, only: [with_plugin: 1]

  alias GoodBase.Features.Results
  alias Mix.Tasks.Goodbase.Plugins.Units

  @commit String.duplicate("b2", 20)
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    for {key, value} <- [{"GOODBASE_TEST_RESULTS", dir}, {"GOODBASE_TEST_COMMIT", @commit}] do
      previous = System.get_env(key)
      System.put_env(key, value)

      on_exit(fn ->
        if previous, do: System.put_env(key, previous), else: System.delete_env(key)
      end)
    end

    :ok
  end

  defp write(dir, apps),
    do:
      Results.write!(dir, %{
        commit: @commit,
        run_at: DateTime.utc_now(),
        partial: true,
        apps: apps,
        results: []
      })

  test "an app that declares no plugin units is refused" do
    assert_raise Mix.Error,
                 ~r/goodbase_web is not an installed plugin with a feature source/,
                 fn ->
                   Units.run(["goodbase_web"])
                 end

    assert_raise Mix.Error, ~r/Usage: mix goodbase.plugins.units <app>/, fn -> Units.run([]) end
  end

  test "it refuses unless the plugin's whole suite ran", %{tmp_dir: dir} do
    with_plugin(fn ->
      assert_raise Mix.Error, ~r/No test run for Goodbase b2b2b2b/, fn ->
        Units.run(["acme_units", "--check"])
      end

      write(dir, ["goodbase"])

      assert_raise Mix.Error,
                   ~r"didn't run acme_units's whole suite. Run mix test apps/acme_units/test",
                   fn -> Units.run(["acme_units"]) end

      write(dir, ["acme_units"])

      assert_raise Mix.Error, ~r"acme_units is not in .*/apps. Copy the plugin there", fn ->
        Units.run(["acme_units"])
      end
    end)
  end
end
