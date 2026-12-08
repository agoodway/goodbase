defmodule GoodBase.DebugLog.SettingsTest do
  use ExUnit.Case, async: false

  alias GoodBase.DebugLog.Settings

  setup do
    original = Application.get_env(:goodbase, GoodBase.DebugLog)
    on_exit(fn -> Application.put_env(:goodbase, GoodBase.DebugLog, original) end)
    :ok
  end

  test "get/1 returns each default when nothing is configured" do
    Application.put_env(:goodbase, GoodBase.DebugLog, [])

    assert Settings.get(:enabled) == true
    assert Settings.get(:retention_days) == 30
    assert Settings.get(:capacity) == 128
    assert Settings.get(:max_bytes) == 65_536
    assert Settings.get(:timeout_ms) == 2_000
  end

  test "get/1 returns a configured override" do
    Application.put_env(:goodbase, GoodBase.DebugLog, retention_days: 7, enabled: false)

    assert Settings.get(:retention_days) == 7
    assert Settings.get(:enabled) == false
    assert Settings.get(:capacity) == 128
  end

  test "validate!/0 accepts the defaults" do
    Application.put_env(:goodbase, GoodBase.DebugLog, [])
    assert Settings.validate!() == :ok
  end

  test "validate!/0 raises for a non-positive retention" do
    Application.put_env(:goodbase, GoodBase.DebugLog, retention_days: 0)
    assert_raise ArgumentError, ~r/retention_days/, fn -> Settings.validate!() end
  end

  test "validate!/0 raises for a non-boolean enabled" do
    Application.put_env(:goodbase, GoodBase.DebugLog, enabled: "yes")
    assert_raise ArgumentError, ~r/enabled/, fn -> Settings.validate!() end
  end
end
