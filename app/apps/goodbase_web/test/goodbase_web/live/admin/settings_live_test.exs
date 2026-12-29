defmodule GoodBaseWeb.Admin.SettingsLiveTest do
  # Settings are cached once per node.
  use GoodBaseWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias GoodBase.RateLimit
  alias GoodBase.Settings
  alias GoodBase.Settings.{Cache, Catalog}
  alias GoodBase.TestEnv

  defmodule ExtendedSource do
    alias GoodBase.Settings.Setting
    def key, do: "extended"
    def name, do: "Extended"

    def settings do
      [
        %Setting{key: "extended:token", label: "Token", type: :secret, default: "initial-secret"},
        %Setting{key: "extended:pin", label: "Pin", type: :secret, default: "initial-secret"},
        %Setting{key: "extended:data", label: "Data", type: :json, default: %{}}
      ]
    end
  end

  setup do
    brand = Application.get_env(:goodbase_web, :brand)
    Application.put_env(:goodbase_web, :brand, name: "GoodBase", mark: "GB")

    on_exit(fn ->
      Application.put_env(:goodbase_web, :brand, brand)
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

    test "masks secret values while editing other types", %{conn: conn} do
      old = Application.get_env(:goodbase, Settings, [])
      Application.put_env(:goodbase, Settings, Keyword.put(old, :sources, [ExtendedSource]))

      on_exit(fn ->
        Cache.delete("extended:token")
        Cache.delete("extended:data")
        Application.put_env(:goodbase, Settings, old)
      end)

      {:ok, view, html} = live(conn, ~p"/admin/settings?section=extended")
      refute html =~ "initial-secret"
      assert has_element?(view, "#extended_token[type=password]")

      html =
        view
        |> form("#settings-form-extended", setting_values: %{token: "new-secret"})
        |> render_submit()

      refute html =~ "new-secret"
      refute html =~ "initial-secret"

      view
      |> form("#settings-form-extended", setting_values: %{token: "", data: ~s({"count":2})})
      |> render_submit()

      assert Settings.get("extended:token") == "new-secret"
      assert Settings.get("extended:data") == %{"count" => 2}
    end

    test "keeps typed and saved secrets out of the debug log", %{conn: conn} do
      TestEnv.put_env_on_exit(:goodbase, Settings, sources: [ExtendedSource])
      on_exit(fn -> Cache.delete("extended:pin") end)
      {:ok, view, _html} = live(conn, ~p"/admin/settings?section=extended")

      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :debug)

      form = form(view, "#settings-form-extended", setting_values: %{pin: "typed-pin"})

      for {event, send_event} <- [{"change", &render_change/1}, {"save", &render_submit/1}] do
        log = capture_log(fn -> send_event.(form) end)
        assert log =~ ~s(HANDLE EVENT "#{event}")
        refute log =~ "typed-pin"
      end

      assert Settings.get("extended:pin") == "typed-pin"
    end

    test "saves an override, then resets it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings")
      assert has_element?(view, "#setting-origin-brand-name", "Config")

      view
      |> form("#settings-form-brand", setting_values: %{name: "Acme", mark: "GB"})
      |> render_submit()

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
        |> form("#settings-form-brand", setting_values: %{name: "Acme", mark: "ACME"})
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
        "setting_values" => %{"enabled" => "false", "retention_days" => "5"}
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
        setting_values: %{api_limit: "250", api_window_seconds: "30"}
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
        setting_values: %{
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

      view |> form("#settings-form-brand", setting_values: %{name: "Edited"}) |> render_change()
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
        setting_values: %{provider: "tigris", bucket: "demo-bucket", public_url: ""}
      )
      |> render_submit()

      assert Settings.get("storage:provider") == "tigris"
      assert Settings.get("storage:bucket") == "demo-bucket"
      assert has_element?(view, "#setting-origin-storage-provider", "Overridden")

      # Test connection against unconfigured tigris credentials reports a clean error
      html = view |> element("#settings-test-storage") |> render_click()
      assert html =~ "Storage connection failed"
    end

    test "renders Authentication settings and enforces lockout and passwordless superadmin guards",
         %{conn: conn, user: superadmin} do
      {:ok, view, _html} = live(conn, ~p"/admin/settings?section=auth")
      assert has_element?(view, "#settings-auth")
      assert has_element?(view, "#setting-auth-magic_link_enabled")
      assert has_element?(view, "#setting-auth-password_enabled")
      assert has_element?(view, "#setting-auth-registration_enabled")
      assert has_element?(view, "#setting-auth-require_email_confirmation")

      # Disabling both login methods shows inline source error and saves nothing
      html =
        view
        |> form("#settings-form-auth",
          setting_values: %{
            magic_link_enabled: false,
            password_enabled: false,
            registration_enabled: true,
            require_email_confirmation: true
          }
        )
        |> render_submit()

      assert has_element?(view, "#settings-error-auth")
      assert html =~ "At least one ready login method must remain enabled"
      assert Settings.get("auth:magic_link_enabled") == true
      assert Settings.get("auth:password_enabled") == true

      # Passwordless superadmin cannot switch to password-only
      assert is_nil(superadmin.hashed_password)

      html =
        view
        |> form("#settings-form-auth",
          setting_values: %{
            magic_link_enabled: false,
            password_enabled: true,
            registration_enabled: true,
            require_email_confirmation: true
          }
        )
        |> render_submit()

      assert has_element?(view, "#settings-error-auth")
      assert html =~ "Set a password in your account settings"
      assert Settings.get("auth:magic_link_enabled") == true

      # Once superadmin has a password, switching to password-only and atomically
      # swapping to magic-link-only both succeed
      passworded = GoodBase.AccountsFixtures.set_password(superadmin)
      conn = log_in_user(build_conn(), passworded)
      {:ok, view, _html} = live(conn, ~p"/admin/settings?section=auth")

      view
      |> form("#settings-form-auth",
        setting_values: %{
          magic_link_enabled: false,
          password_enabled: true,
          registration_enabled: false,
          require_email_confirmation: false
        }
      )
      |> render_submit()

      refute has_element?(view, "#settings-error-auth")
      assert Settings.get("auth:magic_link_enabled") == false
      assert Settings.get("auth:password_enabled") == true
      assert Settings.get("auth:registration_enabled") == false
      assert Settings.get("auth:require_email_confirmation") == false

      # Atomic swap from password-only to magic-link-only in one save
      view
      |> form("#settings-form-auth",
        setting_values: %{
          magic_link_enabled: true,
          password_enabled: false,
          registration_enabled: false,
          require_email_confirmation: false
        }
      )
      |> render_submit()

      assert Settings.get("auth:magic_link_enabled") == true
      assert Settings.get("auth:password_enabled") == false
    end
  end
end
