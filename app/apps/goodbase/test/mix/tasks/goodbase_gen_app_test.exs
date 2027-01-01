defmodule Mix.Tasks.Goodbase.Gen.AppTest do
  use ExUnit.Case, async: false

  alias Ecto.Migration.Runner
  alias GoodBase.Authorization.Catalog
  alias GoodBase.MCP.Policy
  alias GoodBase.TestEnv
  alias Mix.Tasks.Goodbase.Gen.App

  defmodule ExampleGenerator do
    @behaviour GoodBase.AppGenerator

    @impl true
    def option, do: :with_example

    @impl true
    def dependency, do: :goodbase_example

    @impl true
    def config, do: "config :goodbase_example, enabled: true\n"
  end

  defmodule ForceGenerator do
    @behaviour GoodBase.AppGenerator

    @impl true
    def option, do: :force

    @impl true
    def dependency, do: :goodbase_example

    @impl true
    def config, do: ""
  end

  setup do
    original_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "goodbase app gen #{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(tmp_dir, "apps"))
    File.mkdir_p!(Path.join(tmp_dir, "config"))

    on_exit(fn ->
      Mix.shell(original_shell)
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  defp compile_and_cleanup!(file) do
    compiled = Code.compile_file(file)

    on_exit(fn ->
      Enum.each(compiled, fn {mod, _bytecode} ->
        :code.purge(mod)
        :code.delete(mod)
      end)
    end)

    compiled
  end

  test "generates a starter app and config/user_app.exs with --mcp", %{tmp_dir: tmp_dir} do
    unique = System.unique_integer([:positive])
    app = "widget_app_#{unique}"
    mod = "WidgetApp#{unique}"

    File.cd!(tmp_dir, fn ->
      assert :ok =
               App.run([
                 app,
                 "--module",
                 mod,
                 "--brand",
                 "Widgetly",
                 "--mcp"
               ])
    end)

    app_dir = Path.join([tmp_dir, "apps", app])
    user_app_cfg = Path.join([tmp_dir, "config", "user_app.exs"])

    assert File.exists?(Path.join(app_dir, "mix.exs"))
    assert File.exists?(Path.join(app_dir, ".formatter.exs"))
    assert File.exists?(Path.join(app_dir, "priv/repo/migrations/.formatter.exs"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}/application.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}/permissions.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}_web/router.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}_web/live/home_live.ex"))
    assert File.exists?(Path.join(app_dir, "test/test_helper.exs"))
    assert File.exists?(Path.join(app_dir, "test/#{app}_web/live/home_live_test.exs"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}/mcp/tools.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}/mcp/server.ex"))
    assert File.exists?(Path.join(app_dir, "test/#{app}/mcp/tools_test.exs"))
    assert File.exists?(user_app_cfg)

    mix_src = File.read!(Path.join(app_dir, "mix.exs"))
    assert mix_src =~ "compilers: [:phoenix_live_view] ++ Mix.compilers()"
    assert mix_src =~ "listeners: [Phoenix.CodeReloader]"

    for key <- ~w(GOODBASE_APPS GOODBASE_EXCLUDE_APPS), value = System.get_env(key) do
      on_exit(fn -> System.put_env(key, value) end)
      System.delete_env(key)
    end

    File.cp!(
      Path.expand("../../../../../umbrella_apps.exs", __DIR__),
      Path.join(tmp_dir, "umbrella_apps.exs")
    )

    for name <- ~w(goodbase goodbase_web excluded) do
      File.mkdir_p!(Path.join(tmp_dir, "apps/#{name}/priv/repo/migrations"))
      File.touch!(Path.join(tmp_dir, "apps/#{name}/mix.exs"))
    end

    File.write!(Path.join(tmp_dir, "user_apps.exs"), "[exclude: [:excluded]]")

    Mix.Project.in_project(String.to_atom(app), app_dir, fn project ->
      assert ["goodbase.migrate"] = project.project()[:aliases][:"ecto.migrate"]
    end)

    helper_src = File.read!(Path.join(app_dir, "test/test_helper.exs"))
    assert helper_src =~ "GoodBase.FeatureTags.configure_exclusions()"

    cfg_src = File.read!(user_app_cfg)
    assert cfg_src =~ "config :goodbase, GoodBase.MCP, server: #{mod}.MCP.Server"
    refute cfg_src =~ ":brand"
    refute cfg_src =~ ":dashboard_nav"
    Code.string_to_quoted!(cfg_src)

    runtime_cfg = Path.join([tmp_dir, "config", "user_app.runtime.exs"])

    runtime = Config.Reader.read!(runtime_cfg, env: :prod, target: :host, imports: :disabled)
    assert runtime[:goodbase_web][:brand] == [name: "Widgetly", mark: "WI"]

    assert runtime[:goodbase_web][:dashboard_nav][:account][:items][String.to_atom(app)][:label] ==
             "Widgetly"

    # The app registers no units yet, and the catalog check passes with it.
    sources = runtime[:goodbase][:extra_feature_sources]
    assert sources == [{String.to_atom(app), []}]
    configured = Application.get_env(:goodbase, :extra_feature_sources, [])
    TestEnv.put_env_on_exit(:goodbase, :extra_feature_sources, configured ++ sources)
    assert %{problems: []} = GoodBase.Features.Catalog.build(strict: true)

    # Generated files are already formatted
    assert File.read!(Path.join(app_dir, "lib/#{app}/mcp/tools.ex")) =~ "run(fn _args, state ->"
    assert File.read!(Path.join(app_dir, "lib/#{app}_web/router.ex")) =~ ~s(live "/widget-app)

    # Generated tests parse cleanly
    Code.string_to_quoted!(
      File.read!(Path.join(app_dir, "test/#{app}_web/live/home_live_test.exs"))
    )

    Code.string_to_quoted!(File.read!(Path.join(app_dir, "test/#{app}/mcp/tools_test.exs")))

    # Generated Permissions + MCP Tools + MCP Server compile and pass Catalog & Policy validation
    [{perm_mod, _}] = compile_and_cleanup!(Path.join(app_dir, "lib/#{app}/permissions.ex"))
    [{_tools_mod, _}] = compile_and_cleanup!(Path.join(app_dir, "lib/#{app}/mcp/tools.ex"))
    [{server_mod, _}] = compile_and_cleanup!(Path.join(app_dir, "lib/#{app}/mcp/server.ex"))

    original_auth = Application.get_env(:goodbase, GoodBase.Authorization)

    on_exit(fn ->
      Application.put_env(:goodbase, GoodBase.Authorization, original_auth)
    end)

    Application.put_env(:goodbase, GoodBase.Authorization, features: [perm_mod])
    assert Catalog.validate!() == :ok
    assert {:ok, rules} = Policy.build(server_mod)
    assert Map.has_key?(rules, "#{app}_status")
    assert Map.has_key?(rules, "whoami")

    # Accounts that existed before the app get its permission
    GoodBase.DataCase.setup_sandbox(%{async: false})
    account = GoodBase.AccountsFixtures.account_fixture()
    GoodBase.Repo.delete_all(GoodBase.Authorization.RolePermission)
    [migration_path] = Path.wildcard(Path.join(app_dir, "priv/repo/migrations/*.exs"))
    [{migration, _}] = compile_and_cleanup!(migration_path)

    Runner.run(
      GoodBase.Repo,
      GoodBase.Repo.config(),
      1,
      migration,
      :forward,
      :up,
      :up,
      log: false
    )

    granted =
      GoodBase.Repo.query!(
        """
        SELECT r.template_key, p.permission FROM roles r JOIN role_permissions p ON p.role_id = r.id
        WHERE r.account_id = $1 ORDER BY 1
        """,
        [Ecto.UUID.dump!(account.id)]
      )

    assert granted.rows == [["admin", "#{app}:view"], ["member", "#{app}:view"]]

    File.cd!(tmp_dir, fn -> App.run([app, "--module", mod, "--mcp", "--force"]) end)
    assert [^migration_path] = Path.wildcard(Path.join(app_dir, "priv/repo/migrations/*.exs"))
  end

  test "adds a registered generator's dependency and config only with its option", %{
    tmp_dir: tmp_dir
  } do
    TestEnv.put_env_on_exit(:goodbase, :extra_app_generators, example: ExampleGenerator)

    File.cd!(tmp_dir, fn ->
      assert :ok = App.run(["demo_app", "--with-example"])

      assert File.read!("apps/demo_app/mix.exs") =~ """
                   {:goodbase, in_umbrella: true},
                   {:goodbase_example, in_umbrella: true},
                   {:goodbase_web, in_umbrella: true}
             """

      assert File.read!("config/user_app.exs") =~ "config :goodbase_example, enabled: true\n"

      assert :ok = App.run(["demo_app", "--force"])
      refute File.read!("apps/demo_app/mix.exs") =~ "goodbase_example"
      refute File.read!("config/user_app.exs") =~ "goodbase_example"
    end)
  end

  test "rejects an option that no active app registers", %{tmp_dir: tmp_dir} do
    for generators <- [[], [example: false]] do
      TestEnv.put_env_on_exit(:goodbase, :extra_app_generators, generators)

      File.cd!(tmp_dir, fn ->
        assert_raise Mix.Error, "unknown option(s): --with-routines", fn ->
          App.run(["demo_app", "--with-routines"])
        end

        assert File.ls!("apps") == []
      end)
    end
  end

  test "refuses a generator whose option is already taken", %{tmp_dir: tmp_dir} do
    for generators <- [
          [force: ForceGenerator],
          [example: ExampleGenerator, copy: ExampleGenerator]
        ] do
      TestEnv.put_env_on_exit(:goodbase, :extra_app_generators, generators)

      File.cd!(tmp_dir, fn ->
        assert_raise ArgumentError, "duplicate extra_app_generators option", fn ->
          App.run(["demo_app"])
        end
      end)
    end
  end

  test "leaves existing config files untouched without --force", %{tmp_dir: tmp_dir} do
    for name <- ~w(user_app.exs user_app.runtime.exs) do
      File.write!(Path.join([tmp_dir, "config", name]), "# custom config\n")
    end

    File.cd!(tmp_dir, fn ->
      assert :ok = App.run(["demo_app"])
    end)

    for name <- ~w(user_app.exs user_app.runtime.exs) do
      assert File.read!(Path.join([tmp_dir, "config", name])) == "# custom config\n"
    end

    assert_received {:mix_shell, :info, ["\nSkipped config/user_app.exs " <> _]}
    assert_received {:mix_shell, :info, ["\nSkipped config/user_app.runtime.exs " <> _]}
  end

  test "validates app name, upstream names, existing dirs, and umbrella root", %{tmp_dir: tmp_dir} do
    File.cd!(tmp_dir, fn ->
      for upstream <-
            ~w(goodbase goodbase_web goodbase_issues goodbase_runtime goodbase_support goodbase_analytics goodbase_webhooks goodbase_realtime goodbase_search) do
        assert_raise Mix.Error, ~r/refusing to generate upstream app/, fn ->
          App.run([upstream])
        end
      end

      assert_raise Mix.Error, ~r/invalid app name/, fn -> App.run(["BadName"]) end
      assert_raise Mix.Error, ~r/expected a single app name/, fn -> App.run([]) end
      assert_raise Mix.Error, ~r/unknown option/, fn -> App.run(["demo", "--nope"]) end

      File.mkdir_p!(Path.join([tmp_dir, "apps", "taken"]))

      assert_raise Mix.Error, ~r/already exists/, fn ->
        App.run(["taken"])
      end
    end)
  end
end
