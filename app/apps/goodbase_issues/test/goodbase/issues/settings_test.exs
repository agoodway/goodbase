defmodule GoodBase.Issues.SettingsTest do
  # Settings overrides and GoodBase.Issues.Supervisor children are process-global.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Issues.{Config, LocalWriter, Retention, SettingsSource, TelemetryCapture}
  alias GoodBase.Settings
  alias GoodBase.Settings.{Cache, Catalog}

  @issue_keys [
    "issues:local_enabled",
    "issues:browser_enabled",
    "issues:cloud_enabled",
    "issues:retention_days"
  ]

  @env_vars [
    "ISSUES_LOCAL_ENABLED",
    "ISSUES_BROWSER_ENABLED",
    "ISSUES_CLOUD_ENABLED",
    "ISSUES_RETENTION_DAYS"
  ]

  setup do
    saved_env =
      for key <- [
            :local_enabled,
            :browser_enabled,
            :cloud_enabled,
            :retention_days,
            :api_url,
            :api_key,
            :project_id
          ] do
        {key, Application.fetch_env(:goodbase_issues, key)}
      end

    on_exit(fn ->
      Enum.each(@env_vars, &System.delete_env/1)

      Enum.each(saved_env, fn
        {key, {:ok, value}} -> Application.put_env(:goodbase_issues, key, value)
        {key, :error} -> Application.delete_env(:goodbase_issues, key)
      end)

      Enum.each(@issue_keys, &Cache.delete/1)
      GoodBase.Issues.Supervisor.sync()
    end)

    %{scope: user_scope_fixture()}
  end

  test "SettingsSource is registered in GoodBase.Settings.Catalog" do
    assert SettingsSource in Catalog.sources()

    for key <- @issue_keys do
      assert {:ok, _setting} = Catalog.fetch(key)
    end
  end

  test "Config resolves overrides, config, env locks, and defaults through GoodBase.Settings",
       %{scope: scope} do
    # In config/test.exs local, browser, and cloud are configured false; retention uses default 30.
    assert Config.local_enabled?() == false
    assert Config.browser_enabled?() == false
    assert Config.cloud_enabled?() == false
    assert Config.retention_days() == 30

    assert :ok = Settings.put("issues:browser_enabled", true, scope)
    assert :ok = Settings.put("issues:retention_days", 14, scope)
    assert Config.browser_enabled?() == true
    assert Config.retention_days() == 14

    # Env var locks the setting and ignores overrides.
    Application.put_env(:goodbase_issues, :retention_days, 90)
    System.put_env("ISSUES_RETENTION_DAYS", "90")
    setting = Catalog.fetch!("issues:retention_days")

    assert Settings.locked?(setting)
    assert Settings.origin(setting) == :env
    assert Config.retention_days() == 90
    assert {:error, :locked} = Settings.put("issues:retention_days", "7", scope)
  end

  test "toggling issues:local_enabled starts and stops LocalWriter, Retention, and TelemetryCapture",
       %{scope: scope} do
    GoodBase.TestEnv.put_env_on_exit(
      :goodbase,
      :selected_workloads,
      MapSet.new(goodbase_issues: :retention)
    )

    refute Process.whereis(LocalWriter)
    refute Process.whereis(Retention)
    refute Process.whereis(TelemetryCapture)

    assert :ok = Settings.put("issues:local_enabled", true, scope)
    assert is_pid(Process.whereis(LocalWriter))
    assert is_pid(Process.whereis(Retention))
    assert is_pid(Process.whereis(TelemetryCapture))

    assert :ok = Settings.put("issues:local_enabled", false, scope)
    refute Process.whereis(LocalWriter)
    refute Process.whereis(Retention)
    refute Process.whereis(TelemetryCapture)
  end

  test "toggling issues:cloud_enabled reconciles TelemetryCapture and cloud_configured?",
       %{scope: scope} do
    Application.put_env(:goodbase_issues, :api_url, "https://issues.example.test")
    Application.put_env(:goodbase_issues, :api_key, "gi_test_key")
    Application.put_env(:goodbase_issues, :project_id, "proj_test")

    refute Config.cloud_configured?()
    refute Process.whereis(TelemetryCapture)

    assert :ok = Settings.put("issues:cloud_enabled", true, scope)
    assert Config.cloud_configured?()
    assert is_pid(Process.whereis(TelemetryCapture))
    refute Process.whereis(LocalWriter)

    assert :ok = Settings.put("issues:cloud_enabled", false, scope)
    refute Config.cloud_configured?()
    refute Process.whereis(TelemetryCapture)
  end

  describe "/admin/settings Error tracking panel" do
    setup :register_and_log_in_superadmin

    test "renders, saves, and resets error tracking overrides", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings?section=issues")

      assert has_element?(view, "#settings-issues")
      assert has_element?(view, "#setting-issues-local_enabled")
      assert has_element?(view, "#setting-issues-browser_enabled")
      assert has_element?(view, "#setting-issues-cloud_enabled")
      assert has_element?(view, "#setting-issues-retention_days")

      view
      |> form("#settings-form-issues",
        issues: %{
          local_enabled: true,
          browser_enabled: true,
          cloud_enabled: false,
          retention_days: "45"
        }
      )
      |> render_submit()

      assert Config.local_enabled?() == true
      assert Config.browser_enabled?() == true
      assert Config.cloud_enabled?() == false
      assert Config.retention_days() == 45
      assert is_pid(Process.whereis(LocalWriter))
      assert has_element?(view, "#setting-origin-issues-local_enabled", "Overridden")
      assert has_element?(view, "#setting-origin-issues-retention_days", "Overridden")

      view |> element("#setting-reset-issues-retention_days") |> render_click()
      assert Config.retention_days() == 30
      refute has_element?(view, "#setting-reset-issues-retention_days")
    end
  end
end
