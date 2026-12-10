defmodule GoodBaseWeb.Admin.SettingsLiveTest do
  # Settings are cached once per node.
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GoodBase.RateLimit
  alias GoodBase.Settings
  alias GoodBase.Settings.{Cache, Catalog}

  setup do
    on_exit(fn ->
      System.delete_env("DEBUG_LOG_RETENTION_DAYS")
      System.delete_env("RATE_LIMIT_ENABLED")
      System.delete_env("CACHE_ENABLED")

      Enum.each(Catalog.grouped(), fn {_source, settings} ->
        Enum.each(settings, &Cache.delete(&1.key))
      end)
    end)
  end

  describe "access" do
    test "signed-out users go to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/settings")
    end

    test "non-superadmins get a 404", %{conn: conn} do
      %{conn: conn} = register_and_log_in_user(%{conn: conn})
      assert_error_sent 404, fn -> get(conn, ~p"/admin/settings") end
    end
  end

  describe "page" do
    setup :register_and_log_in_superadmin

    test "saves an override, then resets it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings")
      assert has_element?(view, "#setting-origin-brand-name", "Config")

      view |> form("#settings-form-brand", brand: %{name: "Acme", mark: "GB"}) |> render_submit()

      assert Settings.get("brand:name") == "Acme"
      assert has_element?(view, "#setting-origin-brand-name", "Overridden")
      # Unchanged, so no override.
      assert has_element?(view, "#setting-origin-brand-mark", "Config")

      view |> element("#setting-reset-brand-name") |> render_click()
      assert Settings.get("brand:name") == "GoodBase"
      refute has_element?(view, "#setting-reset-brand-name")
    end

    test "an invalid value saves nothing in its panel", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings")

      html =
        view
        |> form("#settings-form-brand", brand: %{name: "Acme", mark: "ACME"})
        |> render_submit()

      assert html =~ "must be at most 3 characters"
      assert Settings.get("brand:name") == "GoodBase"
      assert has_element?(view, "#brand_name[value=Acme]")
    end

    test "a setting the environment sets is read-only", %{conn: conn} do
      System.put_env("DEBUG_LOG_RETENTION_DAYS", "30")
      {:ok, view, _html} = live(conn, ~p"/admin/settings?section=debug_log")

      assert has_element?(view, "#debug_log_retention_days[disabled]")
      assert has_element?(view, "#setting-origin-debug_log-retention_days", "Environment")

      render_submit(view, "save", %{
        "source" => "debug_log",
        "debug_log" => %{"enabled" => "false", "retention_days" => "5"}
      })

      assert Settings.get("debug_log:retention_days") == 30
    end

    test "saves and resets rate limiting overrides from the Rate limiting panel", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings?section=rate_limit")

      assert has_element?(view, "#settings-rate_limit")
      assert has_element?(view, "#settings-toggle-groups-rate_limit", "Collapse all")
      assert has_element?(view, "#setting-rate_limit-enabled")
      assert has_element?(view, "#setting-rate_limit-api_limit")
      assert has_element?(view, "#setting-rate_limit-api_window_seconds")

      view
      |> form("#settings-form-rate_limit",
        rate_limit: %{api_limit: "250", api_window_seconds: "30"}
      )
      |> render_submit()

      assert RateLimit.bucket_config(:api) == [scale: 30_000, limit: 250]
      assert has_element?(view, "#setting-origin-rate_limit-api_limit", "Overridden")
      assert has_element?(view, "#setting-origin-rate_limit-api_window_seconds", "Overridden")

      view |> element("#setting-reset-rate_limit-api_limit") |> render_click()
      assert Settings.get("rate_limit:api_limit") == 120
      refute has_element?(view, "#setting-reset-rate_limit-api_limit")
    end

    test "saves cache settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings?section=cache")
      assert has_element?(view, "#settings-form-cache")
      refute has_element?(view, "#settings-toggle-groups-cache")

      view
      |> form("#settings-form-cache",
        cache: %{
          enabled: false,
          feature_flags_ttl_seconds: 60,
          email_templates_ttl_seconds: 300,
          oauth_metadata_ttl_seconds: 60
        }
      )
      |> render_submit()

      assert Settings.get("cache:enabled") == false
      assert Settings.get("cache:feature_flags_ttl_seconds") == 60
      assert has_element?(view, "#setting-origin-cache-enabled", "Overridden")
      assert has_element?(view, "#setting-origin-cache-feature_flags_ttl_seconds", "Overridden")
      assert has_element?(view, "#setting-origin-cache-email_templates_ttl_seconds", "Default")
      assert has_element?(view, "#setting-origin-cache-oauth_metadata_ttl_seconds", "Config")
    end

    test "switches sections from the source rail and falls back on unknown sections", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/admin/settings?section=nonexistent")
      assert has_element?(view, "#settings-brand")
      refute has_element?(view, "#settings-cache")

      view |> element("#settings-nav-cache") |> render_click()
      assert has_element?(view, "#settings-cache")
      refute has_element?(view, "#settings-brand")
    end

    test "searches across all sources and filters by overridden or environment-locked", %{
      conn: conn,
      scope: scope
    } do
      :ok = Settings.put("brand:name", "Acme", scope)
      System.put_env("CACHE_ENABLED", "true")

      {:ok, view, _html} = live(conn, ~p"/admin/settings")

      view |> form("#settings-search", %{q: "ttl"}) |> render_change()
      assert has_element?(view, "#settings-filter-banner")
      assert has_element?(view, "#settings-cache")
      assert has_element?(view, "#setting-cache-feature_flags_ttl_seconds")
      refute has_element?(view, "#settings-brand")

      view |> element("#settings-search-clear") |> render_click()
      refute has_element?(view, "#settings-filter-banner")
      assert has_element?(view, "#settings-brand")

      view |> element("#settings-filter-overridden") |> render_click()
      assert has_element?(view, "#setting-brand-name")
      refute has_element?(view, "#setting-brand-mark")

      view |> element("#settings-filter-locked") |> render_click()
      assert has_element?(view, "#setting-cache-enabled")
      refute has_element?(view, "#setting-brand-name")

      view |> form("#settings-search", %{q: "definitely_no_match"}) |> render_change()
      assert has_element?(view, "#settings-empty")

      view |> element("#settings-clear-filters") |> render_click()
      refute has_element?(view, "#settings-empty")
      assert has_element?(view, "#settings-brand")
    end

    test "tracks unsaved changes and discards them", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings")
      refute has_element?(view, "#settings-discard-brand")

      view |> form("#settings-form-brand", brand: %{name: "Edited"}) |> render_change()
      assert has_element?(view, "#settings-discard-brand")
      assert has_element?(view, "#brand_name[value=Edited]")

      view |> element("#settings-discard-brand") |> render_click()
      refute has_element?(view, "#settings-discard-brand")
      assert has_element?(view, "#brand_name[value=GoodBase]")
    end

    test "renders Storage settings with provider select and Test connection action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings?section=storage")
      assert has_element?(view, "#settings-storage")
      assert has_element?(view, "select#storage_provider")
      assert has_element?(view, "#settings-test-storage", "Test connection")

      view
      |> form("#settings-form-storage",
        storage: %{provider: "tigris", bucket: "demo-bucket", public_url: ""}
      )
      |> render_submit()

      assert Settings.get("storage:provider") == "tigris"
      assert Settings.get("storage:bucket") == "demo-bucket"
      assert has_element?(view, "#setting-origin-storage-provider", "Overridden")

      # Test connection against unconfigured tigris credentials reports a clean error
      html = view |> element("#settings-test-storage") |> render_click()
      assert html =~ "Storage connection failed"
    end
  end
end
