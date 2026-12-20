defmodule GoodBase.SettingsTest do
  # The cache is one per node and its process reads the database.
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.Cache, as: AppCache
  alias GoodBase.{EmailTemplates, FeatureFlags, Settings}
  alias GoodBase.Oauth.MetadataCache
  alias GoodBase.Settings.{Cache, Catalog, Override}
  alias Nebulex.Event.CacheEntryEvent

  setup do
    brand = Application.get_env(:goodbase_web, :brand)
    debug_log = Application.get_env(:goodbase, GoodBase.DebugLog)
    cache_enabled = Application.fetch_env(:goodbase, :cache_enabled)

    on_exit(fn ->
      Application.put_env(:goodbase_web, :brand, brand)
      Application.put_env(:goodbase, GoodBase.DebugLog, debug_log)

      case cache_enabled do
        {:ok, value} -> Application.put_env(:goodbase, :cache_enabled, value)
        :error -> Application.delete_env(:goodbase, :cache_enabled)
      end

      System.delete_env("DEBUG_LOG_RETENTION_DAYS")
      System.delete_env("CACHE_ENABLED")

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

    assert {:error, "must be one of local, s3, r2, tigris, custom"} =
             Settings.put("storage:provider", "dropbox", scope)

    assert Repo.aggregate(Override, :count) == 0

    assert :ok = Settings.put("storage:provider", "r2", scope)
    assert Settings.get("storage:provider") == "r2"
    assert :ok = Settings.put("storage:public_url", "", scope)
    assert Settings.get("storage:public_url") == ""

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

  test "extra_settings_sources merges independently of user sources and skips false/nil" do
    original_extra = Application.get_env(:goodbase, :extra_settings_sources)
    original_settings = Application.get_env(:goodbase, GoodBase.Settings)

    on_exit(fn ->
      if is_nil(original_extra),
        do: Application.delete_env(:goodbase, :extra_settings_sources),
        else: Application.put_env(:goodbase, :extra_settings_sources, original_extra)

      if is_nil(original_settings),
        do: Application.delete_env(:goodbase, GoodBase.Settings),
        else: Application.put_env(:goodbase, GoodBase.Settings, original_settings)
    end)

    defmodule ExtraTestSource do
      @behaviour GoodBase.Settings.Source

      @impl true
      def key, do: "extra_test"

      @impl true
      def name, do: "Extra test"

      @impl true
      def settings do
        [
          %GoodBase.Settings.Setting{
            key: "extra_test:flag",
            label: "Flag",
            description: "Test flag.",
            type: :boolean,
            default: false
          }
        ]
      end
    end

    Application.put_env(:goodbase, :extra_settings_sources,
      disabled: false,
      empty: nil,
      extra_test: ExtraTestSource
    )

    Application.put_env(:goodbase, GoodBase.Settings, sources: [])

    assert ExtraTestSource in Catalog.sources()
    assert :ok = Catalog.validate!()
    assert Settings.get("extra_test:flag") == false

    Application.put_env(:goodbase, :extra_settings_sources, bad: GoodBase.Settings.Sources.Brand)

    assert_raise ArgumentError, ~r/always present/, &Catalog.validate!/0
  end

  describe "cache settings" do
    setup do
      cache = Module.concat(__MODULE__, :"Cache#{System.unique_integer([:positive])}")
      start_supervised!({AppCache, name: cache, bypass_mode: false})
      %{cache: cache, primary: Module.concat(cache, Primary)}
    end

    defp count_repo_queries(fun) do
      caller = self()
      counter = :counters.new(1, [])
      handler_id = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:goodbase, :repo, :query],
          fn _event, _measurements, _metadata, {pid, cnt} ->
            if self() == pid, do: :counters.add(cnt, 1, 1)
          end,
          {caller, counter}
        )

      try do
        result = fun.()
        {result, :counters.get(counter, 1)}
      after
        :telemetry.detach(handler_id)
      end
    end

    test "turning cache:enabled off bypasses read_through and flushes locally without broadcasting",
         %{scope: scope, cache: cache, primary: primary} do
      :ok = AppCache.__primary__().subscribe!(primary, partition: 0)
      calls = :counters.new(1, [])

      loader = fn ->
        :counters.add(calls, 1, 1)
        :computed
      end

      AppCache.with_dynamic_cache(cache, fn ->
        assert AppCache.read_through(:k, loader, ttl: :timer.minutes(1)) == :computed
        assert AppCache.read_through(:k, loader, ttl: :timer.minutes(1)) == :computed
        assert :counters.get(calls, 1) == 1
        assert AppCache.get!(:k) == :computed

        assert :ok = Settings.put("cache:enabled", false, scope)
        refute AppCache.enabled?()

        assert AppCache.read_through(:k, loader, ttl: :timer.minutes(1)) == :computed
        assert AppCache.read_through(:k, loader, ttl: :timer.minutes(1)) == :computed
        assert :counters.get(calls, 1) == 3

        # Run sync_enabled/0 in another process because Coherent uses :broadcast_from.
        Task.async(fn ->
          AppCache.with_dynamic_cache(cache, &AppCache.sync_enabled/0)
        end)
        |> Task.await()

        assert AppCache.get!(:k) == nil
      end)

      refute_received %CacheEntryEvent{}
    end

    test "CACHE_ENABLED locks cache:enabled to its configured value", %{scope: scope} do
      Application.put_env(:goodbase, :cache_enabled, false)
      System.put_env("CACHE_ENABLED", "false")
      setting = Catalog.fetch!("cache:enabled")

      assert Settings.locked?(setting)
      assert Settings.origin(setting) == :env
      refute AppCache.enabled?()
      assert {:error, :locked} = Settings.put("cache:enabled", true, scope)
    end

    test "setting a feature TTL to 0 skips caching for that feature", %{
      scope: scope,
      cache: cache
    } do
      assert {:error, "must be at least 0"} =
               Settings.put("cache:feature_flags_ttl_seconds", "-1", scope)

      assert {:error, "must be at most 86400"} =
               Settings.put("cache:email_templates_ttl_seconds", "86401", scope)

      {:ok, _flag} = FeatureFlags.create_flag(%{name: "ttl_setting_flag", enabled: true})

      AppCache.with_dynamic_cache(cache, fn ->
        assert :ok = Settings.put("cache:feature_flags_ttl_seconds", 0, scope)

        {true, q1} = count_repo_queries(fn -> FeatureFlags.enabled?(:ttl_setting_flag) end)
        {true, q2} = count_repo_queries(fn -> FeatureFlags.enabled?(:ttl_setting_flag) end)
        assert q1 == 1
        assert q2 == 1

        assert :ok = Settings.put("cache:email_templates_ttl_seconds", 0, scope)

        vars = %{"account" => %{"name" => "Acme"}, "url" => "https://example.test"}

        {_, eq1} =
          count_repo_queries(fn -> EmailTemplates.render("accounts:added_to_account", vars) end)

        {_, eq2} =
          count_repo_queries(fn -> EmailTemplates.render("accounts:added_to_account", vars) end)

        assert eq1 == 2
        assert eq2 == 2

        assert :ok = Settings.put("cache:oauth_metadata_ttl_seconds", 0, scope)
        fetches = :counters.new(1, [])

        fetch = fn url ->
          :counters.add(fetches, 1, 1)
          {:ok, %{"client_id" => url}}
        end

        assert {:ok, _} = MetadataCache.fetch("https://client.example/meta.json", fetch)
        assert {:ok, _} = MetadataCache.fetch("https://client.example/meta.json", fetch)
        assert :counters.get(fetches, 1) == 2
      end)
    end
  end

  describe "put_many/2 and Auth source lockout validation" do
    defmodule TestReadyProvider do
      use GoodBase.Auth.LoginMethod

      @impl true
      def key, do: "test_sso"

      @impl true
      def label, do: "Test SSO"

      @impl true
      def default_enabled?, do: false

      @impl true
      def login_path, do: "/auth/test-sso"
    end

    defmodule TestUnreadyProvider do
      use GoodBase.Auth.LoginMethod

      @impl true
      def key, do: "test_unready"

      @impl true
      def label, do: "Test Unready"

      @impl true
      def default_enabled?, do: false

      @impl true
      def login_path, do: "/auth/unready"

      @impl true
      def ready?, do: false
    end

    setup do
      prev_auth = Application.get_env(:goodbase, GoodBase.Auth)

      on_exit(fn ->
        Enum.each(Catalog.grouped(), fn {_source, settings} ->
          Enum.each(settings, &Cache.delete(&1.key))
        end)

        case prev_auth do
          nil -> Application.delete_env(:goodbase, GoodBase.Auth)
          val -> Application.put_env(:goodbase, GoodBase.Auth, val)
        end
      end)

      passworded = user_fixture() |> set_password()
      passwordless = user_fixture()

      %{
        passworded_scope: user_scope_fixture(passworded),
        passwordless_scope: user_scope_fixture(passwordless)
      }
    end

    test "blocks disabling the last ready login method on put/3, put_many/2, and reset/2", %{
      passworded_scope: scope
    } do
      Application.put_env(:goodbase, GoodBase.Auth, methods: [TestUnreadyProvider])

      assert :ok = Settings.put("auth:password_enabled", "false", scope)

      assert {:error, "At least one ready login method must remain enabled."} =
               Settings.put("auth:magic_link_enabled", "false", scope)

      # Enabling an unready pluggable method does not satisfy the lockout guard
      assert {:error, "At least one ready login method must remain enabled."} =
               Settings.put_many(
                 [
                   {"auth:magic_link_enabled", "false"},
                   {"auth:method_test_unready_enabled", "true"}
                 ],
                 scope
               )

      assert Settings.get("auth:magic_link_enabled") == true

      # Resetting a method back to false when it is the only enabled method is also blocked
      Application.put_env(:goodbase, GoodBase.Auth,
        magic_link_enabled: false,
        password_enabled: false,
        methods: [TestReadyProvider]
      )

      assert :ok = Settings.put("auth:method_test_sso_enabled", "true", scope)

      assert {:error, "At least one ready login method must remain enabled."} =
               Settings.reset("auth:method_test_sso_enabled", scope)

      assert Settings.get("auth:method_test_sso_enabled") == true
    end

    test "blocks a passwordless superadmin from making password the only login method", %{
      passwordless_scope: passwordless_scope,
      passworded_scope: passworded_scope
    } do
      assert {:error, msg} = Settings.put("auth:magic_link_enabled", "false", passwordless_scope)
      assert msg =~ "Set a password in your account settings"
      assert Settings.get("auth:magic_link_enabled") == true

      # Succeeds when the acting user has a password
      assert :ok = Settings.put("auth:magic_link_enabled", "false", passworded_scope)
      assert Settings.get("auth:magic_link_enabled") == false
    end

    test "put_many/2 swaps login methods atomically in one save", %{
      passwordless_scope: passwordless_scope,
      passworded_scope: passworded_scope
    } do
      Application.put_env(:goodbase, GoodBase.Auth, methods: [TestReadyProvider])

      # Password-only -> Magic-link-only in one atomic save
      assert :ok = Settings.put("auth:magic_link_enabled", "false", passworded_scope)

      assert :ok =
               Settings.put_many(
                 [
                   {"auth:magic_link_enabled", "true"},
                   {"auth:password_enabled", "false"}
                 ],
                 passworded_scope
               )

      assert Settings.get("auth:magic_link_enabled") == true
      assert Settings.get("auth:password_enabled") == false

      # Passwordless admin can disable magic link + password simultaneously when enabling a ready SSO method
      assert :ok =
               Settings.put_many(
                 [
                   {"auth:magic_link_enabled", "false"},
                   {"auth:password_enabled", "false"},
                   {"auth:method_test_sso_enabled", "true"}
                 ],
                 passwordless_scope
               )

      assert Settings.get("auth:magic_link_enabled") == false
      assert Settings.get("auth:method_test_sso_enabled") == true
    end
  end
end
