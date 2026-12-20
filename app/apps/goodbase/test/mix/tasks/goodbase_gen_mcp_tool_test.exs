defmodule Mix.Tasks.Goodbase.Gen.McpToolTest.AdminBoard do
  use GoodBase.MCP.Tools

  def __mcp_app_assets__, do: [{:notebook, "show_board"}, {:other, "admin_status"}]

  access "admin_status", scope: :read, superadmin: true

  tool "admin_status", "Status" do
    run(fn _, _ -> raise "preflight must not execute tools" end)
  end

  access "ui://admin/status.html", scope: :read, superadmin: true

  resource "ui://admin/status.html", "Status" do
    mime_type("text/html;profile=mcp-app")
    read(fn _, _ -> raise "preflight must not read resources" end)
  end
end

defmodule Mix.Tasks.Goodbase.Gen.McpToolTest.Group do
  use Arbor.MCP.Server.Handler
  use Arbor.MCP.Server.DSL, components: [Mix.Tasks.Goodbase.Gen.McpToolTest.AdminBoard]
end

defmodule Mix.Tasks.Goodbase.Gen.McpToolTest do
  use ExUnit.Case, async: false

  alias Arbor.MCP.Server.{Context, RequestContext}
  alias GoodBase.MCP.Policy
  alias GoodBase.{MCPEnv, MCPFixtures, TestEnv}
  alias Mix.Tasks.Goodbase.Gen.McpTool

  setup do
    original_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "goodbase_mcp_tool_gen_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(tmp_dir, "apps/my_app"))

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

  test "generates a compilable read tool component and test", %{tmp_dir: tmp_dir} do
    unique = System.unique_integer([:positive])
    mod_name = "GenMcpApp#{unique}.MCP.WidgetTools"
    rel_path = Macro.underscore(mod_name)

    File.cd!(tmp_dir, fn ->
      assert :ok =
               McpTool.run([
                 "list_widgets",
                 "--app",
                 "my_app",
                 "--module",
                 mod_name,
                 "--scope",
                 "read",
                 "--permission",
                 "members:view"
               ])
    end)

    tool_path = Path.join([tmp_dir, "apps/my_app/lib", "#{rel_path}.ex"])
    test_path = Path.join([tmp_dir, "apps/my_app/test", "#{rel_path}_test.exs"])

    assert File.exists?(tool_path)
    assert File.exists?(test_path)
    Code.string_to_quoted!(File.read!(test_path))

    [{mod, _}] = compile_and_cleanup!(tool_path)
    assert {:ok, rules} = Policy.build(GoodBase.MCP.DefaultServer, :account, [mod])
    assert rules["list_widgets"].scope == "mcp:read"
    assert rules["list_widgets"].permission == "members:view"
  end

  test "generates a tool with a linked ui:// MCP Apps view that passes Policy.build/3", %{
    tmp_dir: tmp_dir
  } do
    unique = System.unique_integer([:positive])
    mod_name = "GenMcpApp#{unique}.MCP.BoardTools"
    rel_path = Macro.underscore(mod_name)

    File.cd!(tmp_dir, fn ->
      assert :ok =
               McpTool.run([
                 "show_board",
                 "--app",
                 "my_app",
                 "--module",
                 mod_name,
                 "--view",
                 "ui://widgets/board.html"
               ])
    end)

    tool_path = Path.join([tmp_dir, "apps/my_app/lib", "#{rel_path}.ex"])
    test_path = Path.join([tmp_dir, "apps/my_app/test", "#{rel_path}_test.exs"])

    test = File.read!(test_path)
    assert test =~ "resources/read"
    assert test =~ "server: GoodBase.MCP.DefaultServer"
    assert test =~ "components: [#{mod_name}]"
    Code.string_to_quoted!(test)

    [{mod, _}] = compile_and_cleanup!(tool_path)
    assert {:ok, rules} = Policy.build(GoodBase.MCP.DefaultServer, :account, [mod])
    assert Map.has_key?(rules, "show_board")
    assert Map.has_key?(rules, "ui://widgets/board.html")
  end

  describe "interactive source generation" do
    @args ~w(show_board --app notebook --view ui://notes/board-v1.html --interactive)
    @client "../clients/mcp-apps/notebook/show_board"
    @tool_path "apps/notebook/lib/notebook/mcp/show_board_tools.ex"
    @test_path "apps/notebook/test/notebook/mcp/show_board_tools_test.exs"
    @asset "apps/notebook/priv/mcp_apps/show_board.html"

    setup %{tmp_dir: root} do
      MCPEnv.put_mcp_env(
        server: GoodBase.MCP.DefaultServer,
        components: [],
        admin_server: nil,
        admin_components: []
      )

      TestEnv.put_env_on_exit(:goodbase, :extra_mcp_components, [])
      TestEnv.put_env_on_exit(:goodbase, :extra_admin_mcp_components, [])
      umbrella = Path.join(root, "app")
      File.mkdir_p!(Path.join(umbrella, "apps/notebook"))
      File.write!(Path.join(umbrella, "mix.exs"), "")
      File.write!(Path.join(umbrella, "apps/notebook/mix.exs"), "")
      %{umbrella: umbrella}
    end

    test "renders the contract example without the fixture server's show_board", %{
      umbrella: dir
    } do
      MCPEnv.put_mcp_env(components: [MCPFixtures.NoteTools])
      templates = Application.app_dir(:goodbase, "priv/templates/mcp_apps")

      File.cd!(dir, fn ->
        for path <- ["config/user_app.exs", "user_apps.exs", "../clients/web/package.json"] do
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "keep")
        end

        assert :ok = McpTool.run(@args)
        assert File.read!("config/user_app.exs") == "keep"
        assert File.read!("user_apps.exs") == "keep"
        assert File.read!("../clients/web/package.json") == "keep"

        assert Jason.decode!(File.read!("#{@client}/view.json")) == %{
                 "app" => "notebook",
                 "tool" => "show_board",
                 "uri" => "ui://notes/board-v1.html"
               }

        for file <-
              ~w(package.json bun.lock tsconfig.json build.ts src/entry.ts src/board.css src/main.test.ts preview/index.ts preview/host.test.ts preview/sandbox.html) do
          assert File.read!("#{@client}/#{file}") == File.read!(Path.join(templates, file))
        end

        refute File.exists?("#{@client}/elixir")
        refute File.exists?("apps/notebook/priv/mcp_apps/show_board.html")

        test = File.read!(@test_path)
        Code.string_to_quoted!(test)
        assert test =~ "use GoodBaseWeb.MCPCase, async: false"
        assert test =~ "GoodBase.MCPEnv.put_mcp_servers("
        assert test =~ "server: GoodBase.MCP.DefaultServer"
        assert test =~ "components: [Notebook.MCP.ShowBoardTools]"
        assert test =~ ~s|call("show_board", 1)|
        assert test =~ "resources/read"

        assert_received {:mix_shell, :info, ["\nRegister" <> steps]}

        assert steps =~
                 "bun install --frozen-lockfile && bun run build && bun run typecheck && bun test"

        assert steps =~ "mix test #{@test_path}"
        assert steps =~ "cd clients/mcp-apps/notebook/show_board && bun run preview"
      end)
    end

    test "printed registrations compose with each environment's own tools", %{umbrella: dir} do
      MCPEnv.put_mcp_env(components: [MCPFixtures.NoteTools])

      File.cd!(dir, fn ->
        second =
          ~w(open_list --app notebook --interactive --view ui://notes/list --module Notebook.ListTools)

        snippets =
          for args <- [@args, second] do
            McpTool.run(args)
            assert_received {:mix_shell, :info, ["\nRegister" <> steps]}
            [_, registration, _] = String.split(steps, "\n\n", parts: 3)
            registration
          end

        config = """
        import Config
        config :goodbase, GoodBase.MCP, components: [Notebook.BaseTools]
        config :goodbase, :extra_mcp_components, reports: Notebook.Reports
        #{Enum.join(snippets, "\n")}
        if config_env() == :prod do
          config :goodbase, GoodBase.MCP, components: [Notebook.ProdTools]
        end
        """

        for env <- [:dev, :prod, :test] do
          settings = Config.Reader.eval!("user_app.exs", config, env: env)[:goodbase]
          expected = if env == :prod, do: Notebook.ProdTools, else: Notebook.BaseTools
          assert settings[GoodBase.MCP][:components] == [expected]
          extra = settings[:extra_mcp_components]
          assert extra[:reports] == Notebook.Reports

          if env == :test do
            assert extra == [reports: Notebook.Reports]
          else
            assert extra[:"notebook.show_board"] == Notebook.MCP.ShowBoardTools
            assert extra[:"notebook.open_list"] == Notebook.ListTools
          end
        end
      end)
    end

    test "uses app and tool names for paths and escapes the description inside a product", %{
      umbrella: dir
    } do
      module = "Notebook.ListTools#{System.unique_integer([:positive])}"
      path = Macro.underscore(module)

      File.cd!(Path.join(dir, "apps/notebook"), fn ->
        description = ~S|Today's "list" #{literal}|
        uri = "ui://plans/../list.html?name=a%20b&v=2"

        args =
          ~w(open_list --app notebook --interactive --module #{module} --permission members:view)

        McpTool.run(args ++ ["--view", uri, "--description", description])

        [{mod, _}] = compile_and_cleanup!("lib/#{path}.ex")
        assert mod.__mcp_app_assets__() == [{:notebook, "open_list"}]
        assert {:ok, rules} = Policy.build(GoodBase.MCP.DefaultServer, :account, [mod])
        assert rules["open_list"].permission == "members:view"
        assert rules[uri].permission == "members:view"
        assert {:ok, tool, _} = mod.handle_get_tool("open_list", %{})
        assert tool.description == description
        assert tool._meta["ui"]["resourceUri"] == uri

        assert tool.annotations == %{
                 readOnlyHint: true,
                 destructiveHint: false,
                 openWorldHint: false
               }

        assert tool.outputSchema["required"] == ["notes"]

        for {era, code} <- [modern: -32_602, legacy: -32_002] do
          request = %RequestContext{
            method: "resources/read",
            request_id: 1,
            request?: true,
            era: era
          }

          assert {:error, %{code: ^code}, _} =
                   Context.with_context(request, fn ->
                     mod.handle_read_resource(uri, %{})
                   end)
        end

        test = File.read!("test/#{path}_test.exs")
        assert test =~ "components: [#{module}]"
        assert test =~ ~s|call("open_list", 1)|
        manifest = File.read!("../../../clients/mcp-apps/notebook/open_list/view.json")

        assert Jason.decode!(manifest) == %{
                 "app" => "notebook",
                 "tool" => "open_list",
                 "uri" => uri
               }
      end)
    end

    test "rejects invalid refresh examples and reserved tools before writing", %{
      umbrella: dir
    } do
      File.cd!(dir, fn ->
        for {args, error} <- [
              {~w(show_board --app notebook --interactive), ~r/requires --view/},
              {@args ++ ~w(--scope write), ~r/requires --scope read/},
              {~w(show_board --app notebook --interactive --view) ++ ["ui://bad name"],
               ~r/invalid --view/},
              {["whoami" | tl(@args)], ~r/already exists/},
              {~w(show_board --app app --view ui://notes/a.html --interactive),
               ~r/does not exist/},
              {~w(show_board --app goodbase --view ui://notes/a.html --interactive),
               ~r/upstream app/}
            ] do
          assert_raise Mix.Error, error, fn -> McpTool.run(args) end
        end

        refute File.exists?("apps/notebook/lib")
        refute File.exists?("../clients")
      end)
    end

    for {source, config, extras} <- [
          {:server, [server: MCPFixtures.Server], []},
          {:components, [components: [MCPFixtures.ViewTools]], []},
          {:extras, [], [views: [MCPFixtures.ViewTools]]}
        ] do
      test "rejects tool and URI collisions from #{source} before writing", %{umbrella: dir} do
        MCPEnv.put_mcp_env(unquote(config))
        TestEnv.put_env_on_exit(:goodbase, :extra_mcp_components, unquote(extras))

        File.cd!(dir, fn ->
          assert_raise Mix.Error, ~r/show_board.*already exists.*ViewTools/, fn ->
            McpTool.run(@args)
          end

          assert_raise Mix.Error, ~r/board.html.*already exists.*ViewTools/, fn ->
            McpTool.run(
              ~w(new_tool --app notebook --view ui://notes/board.html --interactive --force)
            )
          end

          refute File.exists?("apps/notebook/lib")
          refute File.exists?("apps/notebook/test")
          refute File.exists?("../clients")
        end)
      end
    end

    test "force cannot claim a registered module by name alone", %{umbrella: dir} do
      MCPEnv.put_mcp_env(server: MCPFixtures.Server)

      File.cd!(dir, fn ->
        assert_raise Mix.Error, ~r/show_board.*already exists.*ViewTools/, fn ->
          McpTool.run(@args ++ ~w(--module GoodBase.MCPFixtures.ViewTools --force))
        end

        refute File.exists?("apps/notebook/lib")
        refute File.exists?("../clients")
      end)
    end

    test "rejects modules from other files even when no MCP identifiers overlap", %{umbrella: dir} do
      MCPEnv.put_mcp_env(components: [MCPFixtures.NoteTools])

      File.cd!(dir, fn ->
        before = generated_files()

        for module <- [MCPFixtures.NoteTools, GoodBase.MCP.Result], flags <- [[], ["--force"]] do
          error =
            assert_raise Mix.Error, fn ->
              McpTool.run(@args ++ ["--module", inspect(module)] ++ flags)
            end

          assert error.message =~ inspect(module)
          assert error.message =~ Path.basename(module.__info__(:compile)[:source])
        end

        assert generated_files() == before
      end)
    end

    test "rejects the generated test module in an uncompiled test file", %{umbrella: dir} do
      File.cd!(dir, fn ->
        File.mkdir_p!("apps/notebook/test")

        File.write!(
          "apps/notebook/test/other_test.exs",
          "defmodule Notebook.MCP.ShowBoardToolsTest do\nend\n"
        )

        before = generated_files()

        assert_raise Mix.Error, ~r/ShowBoardToolsTest.*other_test.exs/, fn ->
          McpTool.run(@args ++ ["--force"])
        end

        assert generated_files() == before
      end)
    end

    test "force permits the registered owner but not another component's URI", %{umbrella: dir} do
      File.cd!(dir, fn ->
        McpTool.run(@args)
        File.mkdir_p!(Path.dirname(@asset))
        File.write!(@asset, "previous build")
        [{owner, _}] = compile_and_cleanup!(@tool_path)
        MCPEnv.put_mcp_env(components: [owner, GoodBase.MCPAppsFixtures.Catalog])
        args = ~w(show_board --app notebook --interactive --force --view)
        files = [@tool_path, @test_path, "#{@client}/view.json"]
        original = Enum.map(files, &File.read!/1)

        assert_raise Mix.Error, ~r/archive.html.*already exists.*Catalog/, fn ->
          McpTool.run(args ++ ["ui://notes/archive.html"])
        end

        assert Enum.map(files, &File.read!/1) == original
        assert :ok = McpTool.run(@args ++ ["--force"])
        assert :ok = McpTool.run(args ++ ["ui://notes/board-v2.html"])
        for file <- files, do: assert(File.read!(file) =~ "ui://notes/board-v2.html")
        assert File.read!(@asset) == "previous build"
      end)
    end

    test "the Bun destination is reserved even without a registered component", %{umbrella: dir} do
      File.cd!(dir, fn ->
        File.mkdir_p!(Path.dirname(@asset))
        File.write!(@asset, "unrelated HTML")
        before = generated_files()

        for flags <- [[], ["--force"]] do
          assert_raise Mix.Error, ~r/show_board\.html/, fn -> McpTool.run(@args ++ flags) end
        end

        assert generated_files() == before
      end)
    end

    test "a matching manifest never authorizes writing through an asset link", %{umbrella: dir} do
      File.cd!(dir, fn ->
        McpTool.run(@args)
        File.mkdir_p!(Path.dirname(@asset))
        File.write!("admin.html", "admin")

        for link <- [&File.ln_s!/2, &File.ln!/2] do
          link.(Path.expand("admin.html"), @asset)
          before = generated_files()

          assert_raise Mix.Error, ~r/show_board\.html/, fn ->
            McpTool.run(@args ++ ~w(--description Replacement --force))
          end

          assert generated_files() == before
          File.rm!(@asset)
        end
      end)
    end

    test "a nested admin owner reserves its asset, not names in the account catalog", %{
      umbrella: dir
    } do
      MCPEnv.put_mcp_env(admin_server: GoodBase.MCP.DefaultAdminServer)
      TestEnv.put_env_on_exit(:goodbase, :extra_admin_mcp_components, boards: [__MODULE__.Group])

      File.cd!(dir, fn ->
        before = generated_files()
        assert_raise Mix.Error, ~r/show_board\.html.*AdminBoard/, fn -> McpTool.run(@args) end
        assert generated_files() == before

        assert :ok =
                 McpTool.run(
                   ~w(admin_status --app notebook --view ui://admin/status.html --interactive)
                 )
      end)
    end

    test "force cannot overwrite a shared asset even with the correct account manifest", %{
      umbrella: dir
    } do
      File.cd!(dir, fn ->
        McpTool.run(@args)
        [{owner, _}] = compile_and_cleanup!(@tool_path)

        MCPEnv.put_mcp_env(
          components: [owner],
          admin_server: GoodBase.MCP.DefaultAdminServer,
          admin_components: [__MODULE__.Group]
        )

        File.mkdir_p!(Path.dirname(@asset))
        File.write!(@asset, "admin HTML")
        before = generated_files()

        assert_raise Mix.Error, ~r/show_board\.html.*AdminBoard/, fn ->
          McpTool.run(@args ++ ~w(--force --description Replacement))
        end

        assert generated_files() == before
      end)
    end

    test "an unregistered manifest reserves its tool and URI across products", %{umbrella: dir} do
      File.cd!(dir, fn ->
        McpTool.run(@args)
        File.mkdir_p!("apps/planner")
        File.write!("apps/planner/mix.exs", "")
        before = generated_files()
        planner = ~w(--app planner --interactive --view ui://plans/list.html)

        File.cd!("apps/planner", fn ->
          for flags <- [[], ["--force"]] do
            assert_raise Mix.Error, ~r/board-v1\.html.*show_board\/view.json/, fn ->
              McpTool.run(
                ~w(open_list --app planner --view ui://notes/board-v1.html --interactive) ++ flags
              )
            end

            assert_raise Mix.Error, ~r/tool show_board.*notebook\/show_board\/view.json/, fn ->
              McpTool.run(["show_board" | planner] ++ flags)
            end
          end
        end)

        assert generated_files() == before
        assert :ok = McpTool.run(["open_list" | planner])

        upgrade =
          ~w(show_board --app notebook --view ui://notes/board-v2.html --interactive --force)

        assert :ok = McpTool.run(upgrade)
      end)
    end

    for {field, value} <- [{"app", "planner"}, {"tool", "open_list"}] do
      test "force rejects a valid manifest for a different #{field} without writes", %{
        umbrella: dir
      } do
        File.cd!(dir, fn ->
          McpTool.run(@args)
          path = "#{@client}/view.json"
          manifest = Jason.decode!(File.read!(path))
          File.write!(path, Jason.encode!(Map.put(manifest, unquote(field), unquote(value))))
          before = generated_files()

          assert_raise Mix.Error, ~r/without a matching .*view.json/, fn ->
            McpTool.run(@args ++ ~w(--description Replacement --force))
          end

          assert generated_files() == before
        end)
      end
    end

    defp generated_files do
      for path <- Path.wildcard("../**/*", match_dot: true), into: %{} do
        {path, if(File.dir?(path), do: :directory, else: File.read!(path))}
      end
    end

    test "a read-only clients directory leaves no component or test and permits a retry", %{
      umbrella: dir
    } do
      File.cd!(dir, fn ->
        File.mkdir_p!("../clients/web")
        File.write!("../clients/web/package.json", "keep")
        before = generated_files()

        with_read_only_directory("../clients", fn ->
          assert_raise File.Error, ~r/clients/, fn -> McpTool.run(@args) end
        end)

        assert generated_files() == before
        assert :ok = McpTool.run(@args)
        assert File.regular?("#{@client}/view.json")
      end)
    end

    test "a late browser failure rolls back force replacements and new files", %{umbrella: dir} do
      File.cd!(dir, fn ->
        McpTool.run(@args)
        File.write!(@tool_path, "# local edit\n", [:append])
        File.write!(@test_path, "# custom test\n", [:append])
        File.write!("#{@client}/package.json", "custom package")
        File.write!("#{@client}/unrelated.txt", "keep")
        File.rm!("#{@client}/build.ts")
        File.rm!("#{@client}/preview/index.ts")
        before = generated_files()
        upgrade = ~w(show_board --app notebook --interactive --force --view ui://notes/v2.html)

        with_read_only_directory("#{@client}/preview", fn ->
          assert_raise File.Error, ~r/preview/, fn -> McpTool.run(upgrade) end
        end)

        assert generated_files() == before
        assert :ok = McpTool.run(upgrade)
        assert File.read!(@tool_path) =~ "ui://notes/v2.html"
        assert File.regular?("#{@client}/preview/index.ts")
        assert File.read!("#{@client}/unrelated.txt") == "keep"
      end)
    end

    defp with_read_only_directory(dir, fun) do
      mode = File.stat!(dir).mode
      File.chmod!(dir, 0o555)

      try do
        fun.()
      after
        File.chmod!(dir, mode)
      end
    end

    test "preflights all destinations including browser files and links before writing", %{
      umbrella: dir
    } do
      File.cd!(dir, fn ->
        for path <- [@test_path, "#{@client}/src/main.ts", "#{@client}/preview/index.ts"] do
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "keep")

          assert_raise Mix.Error, ~r/already exists/, fn ->
            McpTool.run(@args)
          end

          assert_raise Mix.Error, ~r/refusing to overwrite/, fn ->
            McpTool.run(@args ++ ["--force"])
          end

          assert File.read!(path) == "keep"
          refute File.exists?(@tool_path)
          refute File.exists?("#{@client}/view.json")
          File.rm!(path)
        end

        File.ln_s!(dir, "apps/notebook/lib")

        assert_raise Mix.Error, ~r/expected a directory/, fn ->
          McpTool.run(@args ++ ["--force"])
        end

        refute File.exists?("#{@client}/view.json")
      end)
    end

    test "force refreshes only the selected tool and keeps unrelated files", %{
      umbrella: dir
    } do
      File.cd!(dir, fn ->
        McpTool.run(@args)
        original = File.read!("#{@client}/src/main.ts")
        File.write!("#{@client}/src/main.ts", "old")
        File.write!("#{@client}/src/custom.ts", "keep")
        McpTool.run(@args ++ ~w(--description Updated --force))
        assert File.read!(@tool_path) =~ ~s|tool "show_board", "Updated"|
        assert File.read!("#{@client}/src/main.ts") == original
        assert File.read!("#{@client}/src/custom.ts") == "keep"

        args =
          ~w(other --app notebook --module Notebook.MCP.ShowBoardTools --view ui://notes/other --interactive --force)

        assert_raise Mix.Error, ~r/not generated for other/, fn ->
          McpTool.run(args)
        end

        refute File.exists?("../clients/mcp-apps/notebook/other")
      end)
    end
  end

  test "validates upstream apps, tool names, scopes, permissions, and view URIs", %{
    tmp_dir: tmp_dir
  } do
    File.cd!(tmp_dir, fn ->
      for upstream <-
            ~w(goodbase goodbase_web goodbase_issues goodbase_runtime goodbase_support goodbase_analytics goodbase_webhooks goodbase_realtime goodbase_search) do
        assert_raise Mix.Error, ~r/refusing to generate into upstream app/, fn ->
          McpTool.run(["list_items", "--app", upstream])
        end
      end

      assert_raise Mix.Error, ~r/invalid tool name/, fn ->
        McpTool.run(["BadTool", "--app", "my_app"])
      end

      assert_raise Mix.Error, ~r/invalid --scope/, fn ->
        McpTool.run(["list_items", "--app", "my_app", "--scope", "admin"])
      end

      assert_raise Mix.Error, ~r/invalid --permission/, fn ->
        McpTool.run(["list_items", "--app", "my_app", "--permission", "no_colon"])
      end

      assert_raise Mix.Error, ~r/invalid --view/, fn ->
        McpTool.run(["list_items", "--app", "my_app", "--view", "https://example.com/a.html"])
      end
    end)
  end
end
