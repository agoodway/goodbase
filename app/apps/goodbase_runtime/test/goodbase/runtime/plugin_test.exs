defmodule GoodBase.Runtime.PluginTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime
  alias GoodBase.Runtime.{BuildManifest, Generation, Local, Plugin, Production}
  alias GoodBase.TestEnv

  test "one library selects only the host profile's services and head" do
    TestEnv.put_env_on_exit(:goodbase_runtime, :environment, :test)
    TestEnv.put_env_on_exit(:goodbase_runtime, :local_enabled, true)
    TestEnv.put_env_on_exit(:goodbase_runtime, Production, enabled: true)

    assert Runtime.Application.children() == []
    refute head?()

    Application.put_env(:goodbase_runtime, :environment, :dev)
    assert [{Generation, _}] = Runtime.Application.children()
    assert head?()
    assert {"build_" <> _, _} = BuildManifest.snapshot()

    Application.put_env(:goodbase_runtime, :local_enabled, false)
    assert Runtime.Application.children() == []

    Application.put_env(:goodbase_runtime, :environment, :prod)
    assert [%{id: Production.Release}] = Runtime.Application.children()
    refute Local.build?()
    refute head?()
    assert BuildManifest.snapshot() == {nil, %{}}
    assert Runtime.Observation.children() == []
  end

  defp head?, do: Enum.any?(Plugin.registrations(), &(&1.kind == :root_head))
end
