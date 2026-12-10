defmodule Mix.Tasks.Goodbase.Gen.AppTest do
  use ExUnit.Case, async: false

  alias GoodBase.Authorization.Catalog
  alias GoodBase.MCP.Policy
  alias Mix.Tasks.Goodbase.Gen.App

  setup do
    original_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "goodbase_app_gen_#{System.unique_integer([:positive])}"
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

  test "generates a starter app and config/user_app.exs with --mcp and --with-routines", %{
    tmp_dir: tmp_dir
  } do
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
                 "--mcp",
                 "--with-routines"
               ])
    end)

    app_dir = Path.join([tmp_dir, "apps", app])
    user_app_cfg = Path.join([tmp_dir, "config", "user_app.exs"])

    assert File.exists?(Path.join(app_dir, "mix.exs"))
    assert File.exists?(Path.join(app_dir, ".formatter.exs"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}/application.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}/permissions.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}_web/router.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}_web/live/home_live.ex"))
    assert File.exists?(Path.join(app_dir, "priv/repo/migrations/.keep"))
    assert File.exists?(Path.join(app_dir, "test/test_helper.exs"))
    assert File.exists?(Path.join(app_dir, "test/#{app}_web/live/home_live_test.exs"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}/mcp/tools.ex"))
    assert File.exists?(Path.join(app_dir, "lib/#{app}/mcp/server.ex"))
    assert File.exists?(Path.join(app_dir, "test/#{app}/mcp/tools_test.exs"))
    assert File.exists?(user_app_cfg)

    mix_src = File.read!(Path.join(app_dir, "mix.exs"))
    assert mix_src =~ "{:goodbase_routines, in_umbrella: true}"
    Code.string_to_quoted!(mix_src)

    cfg_src = File.read!(user_app_cfg)
    assert cfg_src =~ ~s(name: "Widgetly", mark: "WI")
    assert cfg_src =~ "config :goodbase, GoodBase.MCP, server: #{mod}.MCP.Server"
    assert cfg_src =~ "config :goodbase, :extra_permission_features, routines:"
    assert cfg_src =~ "config :goodbase, :extra_mcp_components,"
    Code.string_to_quoted!(cfg_src)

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
  end

  test "leaves existing config/user_app.exs untouched without --force", %{tmp_dir: tmp_dir} do
    user_app_cfg = Path.join([tmp_dir, "config", "user_app.exs"])
    File.write!(user_app_cfg, "# custom config\n")

    File.cd!(tmp_dir, fn ->
      assert :ok = App.run(["demo_app"])
    end)

    assert File.read!(user_app_cfg) == "# custom config\n"
    assert_received {:mix_shell, :info, ["\nSkipped config/user_app.exs" <> _]}
  end

  test "validates app name, upstream names, existing dirs, and umbrella root", %{tmp_dir: tmp_dir} do
    File.cd!(tmp_dir, fn ->
      for upstream <-
            ~w(goodbase goodbase_web goodbase_routines goodbase_webhooks goodbase_issues goodbase_support) do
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
