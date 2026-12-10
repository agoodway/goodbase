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
      {:ok, view, _html} = live(conn, ~p"/admin/settings")

      assert has_element?(view, "#debug_log_retention_days[disabled]")
      assert has_element?(view, "#setting-origin-debug_log-retention_days", "Environment")

      render_submit(view, "save", %{
        "source" => "debug_log",
        "debug_log" => %{"enabled" => "false", "retention_days" => "5"}
      })

      assert Settings.get("debug_log:retention_days") == 30
    end

    test "saves and resets rate limiting overrides from the Rate limiting panel", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings")

      assert has_element?(view, "#settings-rate_limit")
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
      {:ok, view, _html} = live(conn, ~p"/admin/settings")
      assert has_element?(view, "#settings-form-cache")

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
  end
end
