defmodule GoodBase.CachesTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import Ecto.Query

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Caches
  alias GoodBase.Caches.{Catalog, Namespace, Spec}
  alias GoodBase.Repo
  alias GoodBase.Settings.Override

  setup do
    original = Application.get_env(:goodbase, GoodBase.Caches)
    original_settings_cache = Application.get_env(:goodbase, GoodBase.Settings.Cache)
    clear_shared_caches()

    on_exit(fn ->
      restore_env(:goodbase, GoodBase.Caches, original)
      restore_env(:goodbase, GoodBase.Settings.Cache, original_settings_cache)
      clear_shared_caches()
    end)

    superadmin = superadmin_fixture()
    regular = user_fixture()

    %{
      superadmin_scope: Scope.for_user(superadmin),
      user_scope: Scope.for_user(regular)
    }
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  defp clear_shared_caches do
    _ = Boruta.Cache.delete_all()

    for {key, _value} <- GoodBase.Settings.Cache.all() do
      GoodBase.Settings.Cache.delete(key)
    end
  end

  defp start_dynamic_cache! do
    name = Module.concat(__MODULE__, :"Cache#{System.unique_integer([:positive])}")
    start_supervised!({GoodBase.Cache, name: name, bypass_mode: false})
    name
  end

  defp dynamic_spec(name, opts \\ []) do
    %Spec{
      id: Keyword.get(opts, :id, "dyn"),
      name: Keyword.get(opts, :name, "Dynamic cache"),
      description: "Test Nebulex cache",
      kind: :nebulex,
      module: GoodBase.Cache,
      dynamic_name: name,
      inspectable?: Keyword.get(opts, :inspectable?, true),
      clearable?: Keyword.get(opts, :clearable?, true),
      redact_keys: Keyword.get(opts, :redact_keys, []),
      namespaces:
        Keyword.get(opts, :namespaces, [
          %Namespace{id: "feature_flags", label: "Feature flags", match: :feature_flag},
          %Namespace{
            id: "email_templates",
            label: "Email templates",
            match: :email_template_override
          },
          %Namespace{
            id: "secrets",
            label: "Secrets",
            match: :secret_item,
            redact_values?: true
          }
        ])
    }
  end

  def product_key?({:product, _id}), do: true
  def product_key?(_other), do: false

  describe "Catalog" do
    test "lists upstream caches in order and validates" do
      ids = Catalog.list() |> Enum.map(& &1.id)
      assert ids == ["app", "oauth", "settings"]
      assert :ok = Catalog.validate!()
      assert {:ok, %Spec{id: "oauth", inspectable?: false}} = Catalog.fetch("oauth")
      assert :error = Catalog.fetch("missing")
    end

    test "supports plain keyword/map config and MFA matchers without struct expansion" do
      Application.put_env(:goodbase, GoodBase.Caches,
        caches: [
          [
            id: "custom",
            name: "Custom cache",
            kind: :nebulex,
            module: GoodBase.Cache,
            enabled_fn: {GoodBase.Cache, :enabled?},
            namespaces: [
              %{
                id: "products",
                label: "Products",
                match: {__MODULE__, :product_key?}
              }
            ]
          ]
        ],
        app_namespaces: [
          [id: "products", label: "Products", match: :product]
        ]
      )

      assert :ok = Catalog.validate!()
      assert {:ok, %Spec{id: "custom", namespaces: [product_ns]}} = Catalog.fetch("custom")
      assert Namespace.matches?(product_ns, {:product, 42})
      refute Namespace.matches?(product_ns, {:other, 42})
      assert {:ok, %Spec{namespaces: namespaces}} = Catalog.fetch("app")
      assert Enum.any?(namespaces, &(&1.id == "products"))
    end

    test "rejects duplicate cache IDs, reserved namespace IDs, and unknown config options" do
      dup = [id: "app", name: "Duplicate", kind: :nebulex, module: GoodBase.Cache]
      Application.put_env(:goodbase, GoodBase.Caches, caches: [dup])
      assert_raise ArgumentError, ~r/duplicate cache id/, &Catalog.validate!/0

      reserved = [id: "other", label: "Other", match: :other]
      Application.put_env(:goodbase, GoodBase.Caches, app_namespaces: [reserved])
      assert_raise ArgumentError, ~r/reserved/, &Catalog.validate!/0

      bad_opt = [id: "typo", name: "Typo", kind: :nebulex, module: GoodBase.Cache, bogus: true]
      Application.put_env(:goodbase, GoodBase.Caches, caches: [bad_opt])
      assert_raise ArgumentError, ~r/unknown option/, &Catalog.validate!/0
    end
  end

  describe "Nebulex inspection, browsing, and clearing" do
    test "reports stats without distorting counters, redacts keys/values, and clears entries", %{
      superadmin_scope: scope
    } do
      name = start_dynamic_cache!()
      spec = dynamic_spec(name, redact_keys: ["ssn"])

      GoodBase.Cache.with_dynamic_cache(name, fn ->
        GoodBase.Cache.put!({:feature_flag, "beta"}, %{enabled: true}, ttl: :timer.minutes(5))
        GoodBase.Cache.put!({:feature_flag, "alpha"}, %{enabled: false}, ttl: :timer.minutes(5))

        GoodBase.Cache.put!(
          {:email_template_override, "accounts:welcome"},
          %{subject: "Hi", api_key: "sk_live_secret", ssn: "123-45-6789"},
          ttl: :timer.minutes(2)
        )

        GoodBase.Cache.put!({:secret_item, "k1"}, %{raw: "top-secret"})
        GoodBase.Cache.put!({:stripe_api_key, "acct_1"}, "sk_live_scalar")
        GoodBase.Cache.put!("adhoc:key", "plain-value")

        _ = GoodBase.Cache.get!({:feature_flag, "beta"})
        _ = GoodBase.Cache.get!({:feature_flag, "does_not_exist"})
      end)

      assert {:ok, snapshot} = Caches.inspect_cache(scope, spec)
      assert snapshot.running?
      refute snapshot.bypass?
      assert snapshot.entry_count == 6
      assert is_integer(snapshot.memory_used)
      assert snapshot.stats.hits == 1
      assert snapshot.stats.misses == 1
      assert snapshot.stats.hit_rate == 50.0

      counts = Map.new(snapshot.namespaces, &{&1.id, &1.count})

      assert counts == %{
               "feature_flags" => 2,
               "email_templates" => 1,
               "secrets" => 1,
               "other" => 2
             }

      assert {:ok, %{entries: flag_entries, total_matched: 2}} =
               Caches.list_entries(scope, spec, namespace: "feature_flags")

      assert Enum.map(flag_entries, & &1.key) == [
               {:feature_flag, "alpha"},
               {:feature_flag, "beta"}
             ]

      assert Enum.all?(flag_entries, &(is_integer(&1.ttl_ms) and &1.ttl_ms > 0))

      assert {:ok, %{entries: [searched], total_matched: 1}} =
               Caches.list_entries(scope, spec, query: "welcome")

      assert searched.key == {:email_template_override, "accounts:welcome"}

      assert {:ok, detail} =
               Caches.inspect_entry(scope, spec, {:email_template_override, "accounts:welcome"})

      assert detail.redacted?
      assert detail.value_formatted =~ "[REDACTED]"
      refute detail.value_formatted =~ "sk_live_secret"
      refute detail.value_formatted =~ "123-45-6789"

      assert {:ok, scalar_secret_detail} =
               Caches.inspect_entry(scope, spec, {:stripe_api_key, "acct_1"})

      assert scalar_secret_detail.redacted?
      assert scalar_secret_detail.value_formatted == ~s("[REDACTED]")
      refute scalar_secret_detail.value_formatted =~ "sk_live_scalar"

      assert {:ok, secret_detail} = Caches.inspect_entry(scope, spec, {:secret_item, "k1"})
      assert secret_detail.redacted?
      refute secret_detail.value_formatted =~ "top-secret"

      assert {:ok, after_reads} = Caches.inspect_cache(scope, spec)
      assert after_reads.stats.hits == 1
      assert after_reads.stats.misses == 1

      assert :ok = Caches.delete_entry(scope, spec, {:feature_flag, "alpha"})

      assert {:ok, %{total_matched: 1}} =
               Caches.list_entries(scope, spec, namespace: "feature_flags")

      assert {:ok, 2} = Caches.clear_namespace(scope, spec, "other")
      assert {:ok, %{total_matched: 0}} = Caches.list_entries(scope, spec, namespace: "other")

      assert {:ok, 3} = Caches.flush_cache(scope, spec)
      assert {:ok, %{entry_count: 0}} = Caches.inspect_cache(scope, spec)
    end

    test "clears a namespace spanning multiple delete chunks without skipping keys", %{
      superadmin_scope: scope
    } do
      name = start_dynamic_cache!()
      spec = dynamic_spec(name)

      GoodBase.Cache.with_dynamic_cache(name, fn ->
        for i <- 1..600 do
          GoodBase.Cache.put!({:feature_flag, "flag_#{i}"}, %{enabled: true})
        end

        GoodBase.Cache.put!({:email_template_override, "keep_me"}, %{subject: "Stay"})
      end)

      assert {:ok, 600} = Caches.clear_namespace(scope, spec, "feature_flags")
      assert {:ok, %{entry_count: 1}} = Caches.inspect_cache(scope, spec)
    end
  end

  describe "Boruta OAuth cache" do
    test "hides raw entries while exposing grouped counts and clear actions", %{
      superadmin_scope: scope
    } do
      Boruta.Cache.put!({Boruta.Oauth.Token, :value, "secret_access_token_xyz"}, %{secret: "abc"})
      Boruta.Cache.put!({Boruta.Oauth.Client, "client_1"}, %{secret: "client_secret"})
      Boruta.Cache.put!({Boruta.Oauth.Scope, :all}, ["mcp:read"])

      assert {:error, :not_inspectable} = Caches.list_entries(scope, "oauth")

      assert {:error, :not_inspectable} =
               Caches.inspect_entry(
                 scope,
                 "oauth",
                 {Boruta.Oauth.Token, :value, "secret_access_token_xyz"}
               )

      assert {:error, :not_supported} =
               Caches.delete_entry(
                 scope,
                 "oauth",
                 {Boruta.Oauth.Token, :value, "secret_access_token_xyz"}
               )

      assert {:ok, snapshot} = Caches.inspect_cache(scope, "oauth")
      assert snapshot.running?
      refute snapshot.entries_supported?
      assert snapshot.entry_count == 3

      counts = Map.new(snapshot.namespaces, &{&1.id, &1.count})
      assert counts["tokens"] == 1
      assert counts["clients"] == 1
      assert counts["scopes"] == 1

      assert {:ok, 1} = Caches.clear_namespace(scope, "oauth", "tokens")
      assert {:ok, after_clear} = Caches.inspect_cache(scope, "oauth")
      assert after_clear.entry_count == 2

      assert {:ok, 2} = Caches.flush_cache(scope, "oauth")
      assert {:ok, after_flush} = Caches.inspect_cache(scope, "oauth")
      assert after_flush.entry_count == 0
    end
  end

  describe "Settings cache" do
    test "lists overrides, forbids flush, broadcasts reload, and normalizes disabled reload_ms",
         %{
           superadmin_scope: scope
         } do
      Application.put_env(:goodbase, GoodBase.Settings.Cache, reload_ms: false)
      assert %{reload_ms: nil} = GoodBase.Settings.Cache.info()

      Phoenix.PubSub.subscribe(GoodBase.PubSub, "goodbase:settings")

      Repo.insert!(%Override{key: "brand:name", value: %{"value" => "ReloadedCo"}})
      Repo.insert!(%Override{key: "rate_limit:oauth_token_limit", value: %{"value" => 42}})

      assert :error = GoodBase.Settings.Cache.fetch("brand:name")
      assert {:error, :not_supported} = Caches.flush_cache(scope, "settings")

      assert :ok = Caches.reload_cache(scope, "settings")
      assert_receive {:settings_changed, sender_node} when sender_node == node()
      assert {:ok, "ReloadedCo"} = GoodBase.Settings.Cache.fetch("brand:name")

      assert {:ok, %{entries: entries}} =
               Caches.list_entries(scope, "settings", namespace: "brand")

      assert Enum.any?(entries, &(&1.key == "brand:name"))

      assert {:ok, detail} = Caches.inspect_entry(scope, "settings", "brand:name")
      assert detail.value_formatted =~ "ReloadedCo"
      refute detail.deletable?

      assert {:ok, limit_detail} =
               Caches.inspect_entry(scope, "settings", "rate_limit:oauth_token_limit")

      refute limit_detail.redacted?
      assert limit_detail.value_formatted == "42"
    end
  end

  describe "authorization" do
    test "refuses non-superadmins, impersonating scopes, and demoted superadmins on reads and writes",
         %{
           superadmin_scope: superadmin_scope,
           user_scope: user_scope
         } do
      impersonating = %{superadmin_scope | impersonator: %{user: user_scope.user}}

      assert {:error, :unauthorized} = Caches.list_summaries(user_scope)
      assert {:error, :unauthorized} = Caches.inspect_cache(impersonating, "app")
      assert {:error, :unauthorized} = Caches.list_entries(user_scope, "settings")
      assert {:error, :unauthorized} = Caches.inspect_entry(user_scope, "settings", "brand:name")
      assert {:error, :unauthorized} = Caches.flush_cache(user_scope, "oauth")
      assert {:error, :unauthorized} = Caches.flush_cache(impersonating, "oauth")
      assert {:error, :unauthorized} = Caches.clear_namespace(user_scope, "oauth", "tokens")
      assert {:error, :unauthorized} = Caches.reload_cache(user_scope, "settings")
      assert {:error, :unauthorized} = Caches.delete_entry(user_scope, "app", :foo)

      Repo.update_all(
        from(u in User, where: u.id == ^superadmin_scope.user.id),
        set: [superadmin: false]
      )

      assert {:error, :unauthorized} = Caches.list_summaries(superadmin_scope)
      assert {:error, :unauthorized} = Caches.inspect_cache(superadmin_scope, "app")
      assert {:error, :unauthorized} = Caches.list_entries(superadmin_scope, "settings")
      assert {:error, :unauthorized} = Caches.flush_cache(superadmin_scope, "oauth")
    end
  end
end
