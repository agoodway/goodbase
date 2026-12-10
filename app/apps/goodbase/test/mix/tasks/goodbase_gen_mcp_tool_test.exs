defmodule Mix.Tasks.Goodbase.Gen.McpToolTest do
  use ExUnit.Case, async: false

  alias GoodBase.MCP.Policy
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

    assert File.read!(test_path) =~ "resources/read"
    Code.string_to_quoted!(File.read!(test_path))

    [{mod, _}] = compile_and_cleanup!(tool_path)
    assert {:ok, rules} = Policy.build(GoodBase.MCP.DefaultServer, :account, [mod])
    assert Map.has_key?(rules, "show_board")
    assert Map.has_key?(rules, "ui://widgets/board.html")
  end

  test "validates upstream apps, tool names, scopes, permissions, and view URIs", %{
    tmp_dir: tmp_dir
  } do
    File.cd!(tmp_dir, fn ->
      for upstream <-
            ~w(goodbase goodbase_web goodbase_routines goodbase_webhooks goodbase_issues goodbase_support) do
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
