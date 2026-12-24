defmodule GoodBase.UmbrellaAppsTest do
  use ExUnit.Case, async: false

  @umbrella_root Path.expand("../../../..", __DIR__)
  @config_path Path.join(@umbrella_root, "config/config.exs")
  @test_config_path Path.join(@umbrella_root, "config/test.exs")

  unless Code.ensure_loaded?(GoodBase.UmbrellaApps) do
    Code.require_file(Path.join(@umbrella_root, "umbrella_apps.exs"))
  end

  alias GoodBase.UmbrellaApps

  defp create_fake_umbrella!(apps) do
    root =
      Path.join(
        System.tmp_dir!(),
        "goodbase_umbrella_apps_#{System.unique_integer([:positive])}"
      )

    for app <- apps do
      dir = Path.join([root, "apps", Atom.to_string(app)])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "mix.exs"), "# stub\n")
    end

    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  describe "all_apps/1 and defaults" do
    test "discovers every app under apps/*/mix.exs in sorted order" do
      root =
        create_fake_umbrella!([
          :my_app,
          :goodbase_webhooks,
          :goodbase_web,
          :goodbase,
          :goodbase_issues
        ])

      assert UmbrellaApps.all_apps(root) == [
               :goodbase,
               :goodbase_issues,
               :goodbase_web,
               :goodbase_webhooks,
               :my_app
             ]

      assert UmbrellaApps.active_apps(root, env: %{}) == [
               :goodbase,
               :goodbase_issues,
               :goodbase_web,
               :goodbase_webhooks,
               :my_app
             ]

      assert UmbrellaApps.active_app_paths(root, env: %{}) == [
               "apps/goodbase",
               "apps/goodbase_issues",
               "apps/goodbase_web",
               "apps/goodbase_webhooks",
               "apps/my_app"
             ]

      refute UmbrellaApps.scoped?(root, env: %{})
    end

    test "upstream_apps/0 matches every goodbase* app under apps/" do
      disk_upstream =
        @umbrella_root
        |> Path.join("apps/goodbase*/mix.exs")
        |> Path.wildcard()
        |> Enum.map(&(&1 |> Path.dirname() |> Path.basename() |> String.to_atom()))
        |> Enum.sort()

      assert disk_upstream -- UmbrellaApps.upstream_apps() == []
    end
  end

  test "opt-in apps respect selection, environment precedence and physical removal" do
    defaults = [:goodbase, :goodbase_web, :product]
    opt_in = UmbrellaApps.opt_in_apps()

    if opt_in != [] do
      all = Enum.sort(opt_in ++ defaults)
      root = create_fake_umbrella!(all)
      path = Path.join(root, "user_apps.exs")
      assert UmbrellaApps.scoped?(root, env: %{})
      assert UmbrellaApps.active_apps(root, env: %{}) == defaults

      for app <- opt_in do
        File.write!(path, inspect(include: [app]))
        assert UmbrellaApps.active_apps(root, env: %{}) == Enum.sort([app | defaults])
      end

      for opts <- [[], [exclude: []], [only: defaults]] do
        File.write!(path, inspect(opts))
        assert UmbrellaApps.active_apps(root, env: %{}) == defaults
      end

      for opts <- [[only: all], [include: [hd(opt_in) | opt_in]]] do
        File.write!(path, inspect(opts))
        assert UmbrellaApps.active_apps(root, env: %{}) == all

        assert UmbrellaApps.active_apps(root, env: %{"GOODBASE_EXCLUDE_APPS" => "product"}) ==
                 defaults -- [:product]
      end

      File.write!(path, inspect(include: opt_in, exclude: [:product]))
      assert UmbrellaApps.active_apps(root, env: %{}) == all -- [:product]

      for opts <- [[include: [:missing]], [include: [], only: all]] do
        File.write!(path, inspect(opts))
        assert_raise ArgumentError, fn -> UmbrellaApps.active_apps(root, env: %{}) end
      end

      File.rm!(path)
      named = %{"GOODBASE_APPS" => Enum.join(all, ",")}
      assert UmbrellaApps.active_apps(root, env: named) == all
      for app <- opt_in, do: File.rm_rf!(Path.join(root, "apps/#{app}"))
      assert UmbrellaApps.active_apps(root, env: %{}) == defaults
      assert UmbrellaApps.active_apps(root, env: %{"GOODBASE_APPS" => "all"}) == defaults
      assert_raise ArgumentError, fn -> UmbrellaApps.active_apps(root, env: named) end
    end
  end

  describe "user_apps.exs selection" do
    test "supports :exclude to drop unused optional apps" do
      root =
        create_fake_umbrella!([
          :goodbase,
          :goodbase_web,
          :goodbase_webhooks,
          :goodbase_issues,
          :my_app
        ])

      File.write!(
        Path.join(root, "user_apps.exs"),
        "[exclude: [:goodbase_webhooks, :goodbase_issues]]\n"
      )

      assert UmbrellaApps.active_apps(root, env: %{}) == [:goodbase, :goodbase_web, :my_app]

      assert UmbrellaApps.active_app_paths(root, env: %{}) == [
               "apps/goodbase",
               "apps/goodbase_web",
               "apps/my_app"
             ]

      assert UmbrellaApps.scoped?(root, env: %{})
    end

    test "supports :only as an explicit allowlist" do
      root =
        create_fake_umbrella!([
          :goodbase,
          :goodbase_web,
          :goodbase_webhooks,
          :goodbase_issues,
          :my_app
        ])

      File.write!(
        Path.join(root, "user_apps.exs"),
        "[only: [:my_app, :goodbase_web, :goodbase, :goodbase]]\n"
      )

      assert UmbrellaApps.active_apps(root, env: %{}) == [:goodbase, :goodbase_web, :my_app]
      assert UmbrellaApps.scoped?(root, env: %{})
    end

    test "empty keyword list keeps all apps active" do
      root = create_fake_umbrella!([:goodbase, :goodbase_web, :goodbase_webhooks])
      File.write!(Path.join(root, "user_apps.exs"), "[]\n")

      assert UmbrellaApps.active_apps(root, env: %{}) == [
               :goodbase,
               :goodbase_web,
               :goodbase_webhooks
             ]

      refute UmbrellaApps.scoped?(root, env: %{})
    end

    test "rejects excluding required apps or omitting them from :only" do
      root = create_fake_umbrella!([:goodbase, :goodbase_web, :goodbase_webhooks])
      path = Path.join(root, "user_apps.exs")

      File.write!(path, "[exclude: [:goodbase]]\n")

      assert_raise ArgumentError, ~r/cannot exclude required app/, fn ->
        UmbrellaApps.active_apps(root, env: %{})
      end

      File.write!(path, "[only: [:goodbase]]\n")

      assert_raise ArgumentError, ~r/must include required app.*:goodbase_web/, fn ->
        UmbrellaApps.active_apps(root, env: %{})
      end
    end

    test "rejects unknown apps, conflicting selections, unknown keys, and bad shapes" do
      root = create_fake_umbrella!([:goodbase, :goodbase_web, :goodbase_webhooks])
      path = Path.join(root, "user_apps.exs")

      for {contents, pattern} <- [
            {"[exclude: [:goodbase_webhook]]\n", ~r/unknown app/},
            {"[only: [:goodbase, :goodbase_web], exclude: [:goodbase_webhooks]]\n",
             ~r/cannot combine :only/},
            {"[include: [:goodbase_webhooks], exclude: [:goodbase_webhooks]]\n",
             ~r/\[:goodbase_webhooks\] in both :include and :exclude/},
            {"[skip: [:goodbase_webhooks]]\n", ~r/unknown key/},
            {"[:goodbase, :goodbase_web]\n", ~r/keyword list/},
            {"[exclude: [\"goodbase_webhooks\"]]\n", ~r/list of app atoms/}
          ] do
        File.write!(path, contents)

        assert_raise ArgumentError, pattern, fn ->
          UmbrellaApps.active_apps(root, env: %{})
        end
      end
    end
  end

  describe "environment variable overrides" do
    test "GOODBASE_APPS and GOODBASE_EXCLUDE_APPS override user_apps.exs" do
      root =
        create_fake_umbrella!([
          :goodbase,
          :goodbase_web,
          :goodbase_webhooks,
          :goodbase_issues
        ])

      File.write!(Path.join(root, "user_apps.exs"), "[exclude: [:goodbase_webhooks]]\n")

      assert UmbrellaApps.active_apps(root, env: %{"GOODBASE_APPS" => "all"}) == [
               :goodbase,
               :goodbase_issues,
               :goodbase_web,
               :goodbase_webhooks
             ]

      refute UmbrellaApps.scoped?(root, env: %{"GOODBASE_APPS" => "all"})

      assert UmbrellaApps.active_apps(root,
               env: %{"GOODBASE_APPS" => " goodbase , goodbase_web , goodbase_webhooks "}
             ) == [:goodbase, :goodbase_web, :goodbase_webhooks]

      assert UmbrellaApps.active_apps(root,
               env: %{"GOODBASE_EXCLUDE_APPS" => "goodbase_issues"}
             ) == [:goodbase, :goodbase_web, :goodbase_webhooks]

      # Blank env var falls back to user_apps.exs
      assert UmbrellaApps.active_apps(root, env: %{"GOODBASE_APPS" => "   "}) == [
               :goodbase,
               :goodbase_issues,
               :goodbase_web
             ]
    end

    test "rejects setting both env vars or naming unknown apps" do
      root = create_fake_umbrella!([:goodbase, :goodbase_web, :goodbase_webhooks])

      assert_raise ArgumentError, ~r/set either GOODBASE_APPS or GOODBASE_EXCLUDE_APPS/, fn ->
        UmbrellaApps.active_apps(root,
          env: %{"GOODBASE_APPS" => "all", "GOODBASE_EXCLUDE_APPS" => "goodbase_webhooks"}
        )
      end

      assert_raise ArgumentError, ~r/unknown app "nope"/, fn ->
        UmbrellaApps.active_apps(root, env: %{"GOODBASE_EXCLUDE_APPS" => "nope"})
      end
    end
  end

  describe "config evaluation with optional apps" do
    setup do
      original = %{
        "GOODBASE_APPS" => System.get_env("GOODBASE_APPS"),
        "GOODBASE_EXCLUDE_APPS" => System.get_env("GOODBASE_EXCLUDE_APPS")
      }

      on_exit(fn ->
        Enum.each(original, fn
          {key, nil} -> System.delete_env(key)
          {key, value} -> System.put_env(key, value)
        end)
      end)

      System.delete_env("GOODBASE_APPS")
      System.delete_env("GOODBASE_EXCLUDE_APPS")
      :ok
    end

    test "selecting CDC adds its migrations without enabling capture" do
      root = create_fake_umbrella!([:goodbase, :goodbase_web, :goodbase_cdc])
      File.mkdir_p!(Path.join(root, "config"))
      path = Path.join(root, "config/config.exs")
      File.cp!(@config_path, path)
      File.cp!(@test_config_path, Path.join(root, "config/test.exs"))

      refute Keyword.has_key?(Config.Reader.read!(path, env: :test), :goodbase_cdc)

      File.write!(Path.join(root, "user_apps.exs"), "[include: [:goodbase_cdc]]")
      config = Config.Reader.read!(path, env: :test)

      assert config[:goodbase_cdc][:ecto_repos] == [GoodBase.Repo]
      assert config[:goodbase_cdc][GoodBase.CDC][:enabled] == false
      refute get_in(config, [:goodbase, :extra_plugins, :cdc])
    end

    test "selecting Payments adds its migrations and config without affecting excluded setups" do
      root =
        create_fake_umbrella!([:goodbase, :goodbase_web, :goodbase_webhooks, :goodbase_payments])

      File.mkdir_p!(Path.join(root, "config"))
      path = Path.join(root, "config/config.exs")
      File.cp!(@config_path, path)
      File.cp!(@test_config_path, Path.join(root, "config/test.exs"))

      refute Keyword.has_key?(Config.Reader.read!(path, env: :test), :goodbase_payments)

      File.write!(Path.join(root, "user_apps.exs"), "[include: [:goodbase_payments]]")
      config = Config.Reader.read!(path, env: :test)

      assert config[:goodbase_payments][:ecto_repos] == [GoodBase.Repo]
      assert config[:goodbase_payments][GoodBase.Payments][:default_currency] == "usd"

      assert get_in(config, [:goodbase, :extra_workloads, :goodbase_payments]) ==
               GoodBase.Payments.Application

      # Non-test environment wires all payments hooks, webhooks, PgFlow jobs, and web surfaces.
      File.cp!(Path.join(@umbrella_root, "config/prod.exs"), Path.join(root, "config/prod.exs"))
      prod_config = Config.Reader.read!(path, env: :prod)

      assert get_in(prod_config, [:goodbase_webhooks, :extra_inbound_handlers, :stripe]) ==
               GoodBase.Payments.Stripe.WebhookHandler

      assert get_in(prod_config, [:goodbase, :extra_permission_features, :payments]) ==
               GoodBase.Payments.Permissions

      assert get_in(prod_config, [:goodbase, :extra_notification_sources, :payments]) ==
               GoodBase.Payments.Notifications

      assert get_in(prod_config, [:goodbase, :extra_email_template_sources, :payments]) ==
               GoodBase.Payments.EmailTemplates

      assert get_in(prod_config, [:goodbase, :extra_hook_providers, :payments]) ==
               GoodBase.Payments.Lifecycle

      assert get_in(prod_config, [:goodbase_web, :extra_browser_routers, :payments]) ==
               GoodBase.PaymentsWeb.Router

      assert get_in(prod_config, [:goodbase_web, :dashboard_top_bar, :payments]) ==
               {GoodBase.PaymentsWeb.TopBar, :billing_banner}

      assert get_in(prod_config, [:goodbase_web, :admin_account_sections, :billing, :component]) ==
               GoodBase.PaymentsWeb.Admin.AccountBillingComponent

      pgflow_jobs = get_in(prod_config, [:goodbase, :extra_pgflow_jobs, :payments])
      assert GoodBase.Payments.ReconcileJob in pgflow_jobs
      assert GoodBase.Payments.SeatSyncJob in pgflow_jobs
      assert GoodBase.Payments.UsageReportJob in pgflow_jobs
    end

    test "omits optional app config and cross-app hooks when those apps are excluded" do
      optional =
        ~w(goodbase_analytics goodbase_issues goodbase_support goodbase_webhooks goodbase_realtime goodbase_runtime goodbase_search goodbase_cdc goodbase_payments)a

      excluded =
        @umbrella_root
        |> UmbrellaApps.all_apps()
        |> Enum.filter(&(&1 in optional))
        |> Enum.join(",")

      System.put_env("GOODBASE_EXCLUDE_APPS", excluded)

      # A copy without user_app*.exs, so a product's own registrations stay out.
      root = @umbrella_root |> UmbrellaApps.all_apps() |> create_fake_umbrella!()
      config_path = Path.join(root, "config/config.exs")
      File.mkdir_p!(Path.dirname(config_path))

      for file <- ~w(config.exs dev.exs test.exs) do
        File.cp!(Path.join([@umbrella_root, "config", file]), Path.join([root, "config", file]))
      end

      {dev_config, _} = Config.Reader.read_imports!(config_path, env: :dev, target: :host)

      refute Keyword.has_key?(dev_config, :goodbase_analytics)
      refute Keyword.has_key?(dev_config, :good_analytics)
      refute Keyword.has_key?(dev_config, :goodbase_issues)
      refute Keyword.has_key?(dev_config, :goodbase_support)
      refute Keyword.has_key?(dev_config, :goodbase_webhooks)
      refute Keyword.has_key?(dev_config, :goodbase_runtime)
      refute Keyword.has_key?(dev_config, :goodbase_cdc)
      refute Keyword.has_key?(dev_config, :goodbase_payments)

      refute get_in(dev_config, [:goodbase, :extra_settings_sources, :issues])
      refute get_in(dev_config, [:goodbase, :extra_permission_features, :analytics])
      assert get_in(dev_config, [:goodbase, GoodBase.Authorization, :features]) == []
      assert get_in(dev_config, [:goodbase, GoodBase.Notifications, :sources]) == []

      assert get_in(dev_config, [:goodbase_web, :extra_browser_routers]) == []
      assert get_in(dev_config, [:goodbase_web, :pre_parser_plugs]) == []
      assert get_in(dev_config, [:goodbase_web, :root_head]) == []
      assert get_in(dev_config, [:goodbase_web, :browser_plugs]) == []
      assert get_in(dev_config, [:goodbase_web, :root_body]) == []
      assert get_in(dev_config, [:goodbase_web, :account_on_mount]) == []

      admin_nav = get_in(dev_config, [:goodbase_web, :admin_nav])
      refute get_in(admin_nav, [:system, :items, :search])
      refute Keyword.has_key?(admin_nav, :errors)
      refute Keyword.has_key?(admin_nav, :support)
      refute Keyword.has_key?(admin_nav, :analytics)

      {test_config, _} = Config.Reader.read_imports!(config_path, env: :test, target: :host)
      refute Keyword.has_key?(test_config, :goodbase_analytics)
      refute Keyword.has_key?(test_config, :good_analytics)
      refute Keyword.has_key?(test_config, :goodbase_issues)
      refute Keyword.has_key?(test_config, :goodbase_webhooks)
      refute Keyword.has_key?(test_config, :goodbase_runtime)
      refute Keyword.has_key?(test_config, :goodbase_cdc)
    end

    test "test.exs does not clobber user_app.exs registries" do
      user_config = [
        goodbase: [
          {GoodBase.Authorization, [features: [MyApp.Permissions]]},
          {GoodBase.Notifications, [sources: [MyApp.Notifications]]},
          {GoodBase.EmailTemplates, [sources: [MyApp.Emails]]}
        ],
        goodbase_web: [
          browser_plugs: [my_plug: MyAppWeb.Plug],
          root_body: [my_widget: {MyAppWeb.Widget, :render}]
        ]
      ]

      test_config = Config.Reader.read!(@test_config_path, env: :test, target: :host)
      merged = Config.Reader.merge(user_config, test_config)

      assert get_in(merged, [:goodbase, GoodBase.Authorization, :features]) == [MyApp.Permissions]

      assert get_in(merged, [:goodbase, GoodBase.Notifications, :sources]) == [
               MyApp.Notifications
             ]

      assert get_in(merged, [:goodbase, GoodBase.EmailTemplates, :sources]) == [MyApp.Emails]
      assert get_in(merged, [:goodbase_web, :browser_plugs, :my_plug]) == MyAppWeb.Plug

      assert get_in(merged, [:goodbase_web, :root_body]) == [
               my_widget: {MyAppWeb.Widget, :render}
             ]
    end
  end
end
