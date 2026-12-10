defmodule GoodBase.SettingsTest do
  # The cache is one per node and its process reads the database.
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.Settings
  alias GoodBase.Settings.{Cache, Catalog, Override}

  setup do
    brand = Application.get_env(:goodbase_web, :brand)
    debug_log = Application.get_env(:goodbase, GoodBase.DebugLog)

    on_exit(fn ->
      Application.put_env(:goodbase_web, :brand, brand)
      Application.put_env(:goodbase, GoodBase.DebugLog, debug_log)
      System.delete_env("DEBUG_LOG_RETENTION_DAYS")

      Enum.each(Catalog.grouped(), fn {_source, settings} ->
        Enum.each(settings, &Cache.delete(&1.key))
      end)
    end)

    %{scope: user_scope_fixture()}
  end

  test "a value comes from the override, then config, then the default", %{scope: scope} do
    Application.put_env(:goodbase_web, :brand, [])
    assert Settings.get("brand:name") == "GoodBase"

    Application.put_env(:goodbase_web, :brand, name: "Acme")
    assert Settings.get("brand:name") == "Acme"

    assert :ok = Settings.put("brand:name", "  Acme Cloud ", scope)
    assert Settings.get("brand:name") == "Acme Cloud"
    assert Repo.get_by!(Override, key: "brand:name").value == %{"value" => "Acme Cloud"}

    assert :ok = Settings.reset("brand:name", scope)
    assert Settings.get("brand:name") == "Acme"
    refute Repo.get_by(Override, key: "brand:name")
  end

  test "a configured value of the wrong type is skipped" do
    Application.put_env(:goodbase_web, :brand, name: "", mark: :ac)
    assert Settings.get("brand:name") == "GoodBase"
    assert Settings.get("brand:mark") == "GB"
  end

  test "put/3 refuses an invalid value and stores nothing", %{scope: scope} do
    assert {:error, "must be a whole number"} =
             Settings.put("debug_log:retention_days", "7d", scope)

    assert {:error, "must be at least 1"} = Settings.put("debug_log:retention_days", "0", scope)
    assert {:error, "can't be blank"} = Settings.put("brand:name", "   ", scope)
    assert {:error, "must be at most 3 characters"} = Settings.put("brand:mark", "ACME", scope)
    assert {:error, "must be on or off"} = Settings.put("debug_log:enabled", "yes", scope)
    assert {:error, :not_found} = Settings.put("brand:nope", "x", scope)
    assert Repo.aggregate(Override, :count) == 0

    assert :ok = Settings.put("debug_log:retention_days", "7", scope)
    assert GoodBase.DebugLog.Settings.get(:retention_days) == 7
  end

  test "the environment locks a setting to its configured value", %{scope: scope} do
    assert :ok = Settings.put("debug_log:retention_days", "7", scope)

    Application.put_env(:goodbase, GoodBase.DebugLog, retention_days: 90)
    System.put_env("DEBUG_LOG_RETENTION_DAYS", "90")
    setting = Catalog.fetch!("debug_log:retention_days")

    assert Settings.locked?(setting)
    assert Settings.origin(setting) == :env
    assert Settings.get("debug_log:retention_days") == 90
    assert {:error, :locked} = Settings.put("debug_log:retention_days", "14", scope)
    assert {:error, :locked} = Settings.reset("debug_log:retention_days", scope)
  end

  test "switching capture on and off starts and stops the debug log", %{scope: scope} do
    refute Process.whereis(GoodBase.DebugLog.Supervisor)

    assert :ok = Settings.put("debug_log:enabled", "true", scope)
    assert is_pid(Process.whereis(GoodBase.DebugLog.Writer))

    assert :ok = Settings.put("debug_log:enabled", "false", scope)
    refute Process.whereis(GoodBase.DebugLog.Supervisor)
    refute Process.whereis(GoodBase.DebugLog.Writer)
  end

  test "another node's change reloads the cache from the database" do
    Repo.insert!(%Override{key: "brand:mark", value: %{"value" => "AC"}})
    Repo.insert!(%Override{key: "brand:gone", value: %{"value" => "x"}})
    Repo.insert!(%Override{key: "debug_log:retention_days", value: %{"value" => 0}})

    send(Cache, {:settings_changed, :other@host})
    _ = :sys.get_state(Cache)

    assert Settings.get("brand:mark") == "AC"
    assert Cache.fetch("brand:gone") == :error
    assert Cache.fetch("debug_log:retention_days") == :error
  end

  test "the periodic reload drops an override deleted behind the cache's back", %{scope: scope} do
    assert :ok = Settings.put("brand:mark", "AC", scope)
    Repo.delete_all(Override)

    send(Cache, :reload)
    _ = :sys.get_state(Cache)

    assert Cache.fetch("brand:mark") == :error
  end

  test "validate!/0 refuses an upstream source in config" do
    original = Application.get_env(:goodbase, GoodBase.Settings)
    on_exit(fn -> Application.put_env(:goodbase, GoodBase.Settings, original || []) end)

    Application.put_env(:goodbase, GoodBase.Settings, sources: [GoodBase.Settings.Sources.Brand])
    assert_raise ArgumentError, ~r/always present/, &Catalog.validate!/0
  end
end
