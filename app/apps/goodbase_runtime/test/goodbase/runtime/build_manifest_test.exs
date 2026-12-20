defmodule GoodBase.Runtime.BuildManifestTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.{BuildManifest, Diagnostics, SourceIndex}
  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.TestEnv
  alias GoodBaseWeb.AccountSettingsLive

  test "the automatic inventory respects selection, trust and explicit overrides" do
    {id, manifest} = BuildManifest.snapshot()
    assert Fields.id?(:build, id)

    assert %{path: "app/apps/goodbase_web/lib/goodbase_web/live/account_settings_live.ex"} =
             manifest[AccountSettingsLive]

    TestEnv.put_env_on_exit(:goodbase_runtime, Diagnostics, trusted_apps: [:goodbase_web])
    assert Diagnostics.build_id() == id
    entry = Diagnostics.source_options()[:source_entries][AccountSettingsLive]
    assert {:ok, %{workspace: :verified, line: line}} = SourceIndex.callback(entry, "save")
    assert line > 0

    for opts <- [[trusted_apps: []], [trusted_apps: [:goodbase_web], manifest: %{}]] do
      Application.put_env(:goodbase_runtime, Diagnostics, opts)
      assert Diagnostics.build_id() == nil
      assert Diagnostics.source_options() == [source_entries: %{}]
    end

    Application.put_env(:goodbase_runtime, Diagnostics, trusted_apps: [:goodbase_web])
    TestEnv.put_env_on_exit(:goodbase, :active_apps, [:goodbase])
    assert Diagnostics.build_id() == nil
    assert Diagnostics.source_options() == [source_entries: %{}]
  end

  @tag :tmp_dir
  test "absent compiler evidence never creates a build identity", %{tmp_dir: dir} do
    assert BuildManifest.Compiler.collect(dir, dir, [:goodbase_web]) == {nil, %{}}
  end
end
