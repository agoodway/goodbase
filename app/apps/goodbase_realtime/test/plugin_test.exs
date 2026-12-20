defmodule GoodBase.Realtime.PluginTest do
  use ExUnit.Case, async: false
  alias GoodBase.Realtime.Plugin

  test "the native owner validates before starting counters" do
    assert Code.ensure_loaded?(Plugin)

    assert [%{options: %{scope: :node, startup: :required, supervisor: owner}}] =
             Enum.filter(Plugin.registrations(), &(&1.kind == :runtime))

    GoodBase.TestEnv.put_env_on_exit(:goodbase_realtime, :resources, bad: [audience: :invalid])
    assert_raise MatchError, fn -> owner.start_link([]) end
  end

  test "the native policy rejects unregistered resource names" do
    assert :error = Plugin.authorize("app:changes:example:unknown", %{})
  end
end
