defmodule Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.Board do
  use GoodBase.MCP.Tools

  def __mcp_app_assets__, do: [{:asset_example, "show_board"}]

  access "ui://example/board.html", scope: :read, permission: nil

  resource "ui://example/board.html", "Board" do
    mime_type("text/html;profile=mcp-app")
    read(fn _, _ -> raise "preflight must not execute resource callbacks" end)
  end
end

defmodule Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.Group do
  use Arbor.MCP.Server.Handler
  use Arbor.MCP.Server.DSL, components: [Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.Board]

  def __mcp_app_assets__, do: [{:asset_example, "shared"}]
end

defmodule Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.Server do
  use GoodBase.MCP.Server,
    name: "asset-test",
    version: "1.0.0",
    components: [Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.Group]
end

defmodule Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.AdminBoard do
  use GoodBase.MCP.Tools

  def __mcp_app_assets__, do: [{:asset_example, "admin_board"}, {:asset_example, "shared"}]

  access "ui://example/admin.html", scope: :read, superadmin: true

  resource "ui://example/admin.html", "Admin board" do
    mime_type("text/html;profile=mcp-app")
    read(fn _, _ -> raise "preflight must not execute resource callbacks" end)
  end
end

defmodule Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.AdminGroup do
  use Arbor.MCP.Server.Handler
  use Arbor.MCP.Server.DSL, components: [Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.AdminBoard]
end

defmodule Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.AdminServer do
  use GoodBase.MCP.Server,
    admin: true,
    name: "admin-asset-test",
    version: "1.0.0",
    components: [Mix.Tasks.Goodbase.Mcp.CheckAssetsTest.AdminGroup]
end

defmodule Mix.Tasks.Goodbase.Mcp.CheckAssetsTest do
  use ExUnit.Case, async: false

  import GoodBase.MCPEnv, only: [put_mcp_env: 1]
  import GoodBase.TestEnv, only: [put_env_on_exit: 3]

  alias GoodBase.MCP
  alias Mix.Tasks.Goodbase.Mcp.CheckAssets
  alias __MODULE__.{AdminGroup, AdminServer, Board, Server}

  @moduletag :mcp
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    app = Path.join(dir, "asset_example-1.0.0")
    ebin = Path.join(app, "ebin")
    assets = Path.join(app, "priv/mcp_apps")
    File.mkdir_p!(ebin)
    File.mkdir_p!(assets)
    true = Code.prepend_path(ebin)
    on_exit(fn -> Code.delete_path(ebin) end)

    put_env_on_exit(:goodbase, :extra_mcp_components, [])
    put_env_on_exit(:goodbase, :extra_admin_mcp_components, [])

    put_mcp_env(
      server: MCP.DefaultServer,
      components: [],
      admin_server: nil,
      admin_components: []
    )

    %{board: Path.join(assets, "show_board.html")}
  end

  test "reads the exact packaged bytes from OTP priv independently of the working directory", %{
    board: board,
    tmp_dir: dir
  } do
    html = "\n<!doctype html><title>Board</title>\n"
    File.write!(board, html)
    put_mcp_env(components: [Board])

    File.cd!(dir, fn ->
      assert {:ok, ^html} = MCP.View.read(:asset_example, "show_board")
      assert :ok = CheckAssets.run([])
    end)
  end

  test "returns errors for unknown apps and refuses paths or resource URIs" do
    assert {:error, :bad_name} = MCP.View.read(:unknown_asset_app, "show_board")

    for name <- ["../board", "dir\\board", "ui://example/board.html"] do
      assert {:error, :invalid_tool} = MCP.View.read(:asset_example, name)
    end
  end

  test "reports a missing server-only asset with the source path and build command" do
    put_mcp_env(server: Server)
    error = assert_raise Mix.Error, fn -> CheckAssets.run([]) end
    assert error.message =~ ":asset_example"
    assert error.message =~ "app/apps/asset_example/priv/mcp_apps/show_board.html"
    assert error.message =~ "cd clients/mcp-apps/asset_example/show_board && bun run build"
  end

  test "suggests restoring an asset that no client in the checkout builds", %{tmp_dir: dir} do
    put_mcp_env(components: [Board])
    File.mkdir_p!(Path.join(dir, "clients/mcp-apps/asset_example/other"))
    File.mkdir_p!(Path.join(dir, "app/apps"))

    File.cd!(Path.join(dir, "app/apps"), fn ->
      error = assert_raise Mix.Error, fn -> CheckAssets.run([]) end
      assert error.message =~ "Restore it from the release"
      refute error.message =~ "bun run build"

      File.mkdir_p!(Path.join(dir, "clients/mcp-apps/asset_example/show_board"))
      error = assert_raise Mix.Error, fn -> CheckAssets.run([]) end
      assert error.message =~ "cd clients/mcp-apps/asset_example/show_board && bun run build"
    end)
  end

  test "checks extra-only account assets and rejects empty files", %{board: board} do
    put_mcp_env(components: [Board])

    for empty <- ["", " \n"] do
      File.write!(board, empty)

      assert_raise Mix.Error, ~r/show_board.html.*empty.*bun run build/, fn ->
        CheckAssets.run([])
      end
    end
  end

  test "reserves room for framing and checks both retained and escaped sizes", %{board: board} do
    put_mcp_env(components: [Board])

    # A binary term adds six bytes. JSON doubles each quote and adds two delimiters.
    for limit <- [String.duplicate("x", 983_034), String.duplicate("\"", 491_519)] do
      File.write!(board, limit)
      assert :ok = CheckAssets.run([])

      File.write!(board, limit <> "x")

      assert_raise Mix.Error, ~r/show_board.html.*too large.*bun run build/, fn ->
        CheckAssets.run([])
      end
    end
  end

  test "rejects a view that cannot be encoded as JSON text", %{board: board} do
    put_mcp_env(components: [Board])
    File.write!(board, <<255>>)
    assert_raise Mix.Error, ~r/show_board.html.*UTF-8/, fn -> CheckAssets.run([]) end
  end

  test "checks the admin server even without extras" do
    put_mcp_env(admin_server: AdminServer)
    assert_raise Mix.Error, ~r/admin_board.html/, fn -> CheckAssets.run([]) end
  end

  test "finds nested owners in both audiences and reports a shared asset once" do
    assert {:ok, _} = MCP.Policy.build(Server)
    assert {:ok, _} = MCP.Policy.build(MCP.DefaultAdminServer, :admin, [AdminGroup])

    put_mcp_env(
      server: Server,
      admin_server: MCP.DefaultAdminServer,
      admin_components: [AdminGroup]
    )

    error = assert_raise Mix.Error, fn -> CheckAssets.run([]) end

    for asset <- ["show_board.html", "admin_board.html", "shared.html"] do
      assert length(:binary.matches(error.message, asset)) == 1
    end
  end

  test "checks registered admin extras unless the endpoint is explicitly disabled" do
    put_env_on_exit(:goodbase, :extra_admin_mcp_components, example: AdminGroup)
    assert :ok = CheckAssets.run([])

    config = Application.fetch_env!(:goodbase, MCP)
    put_env_on_exit(:goodbase, MCP, Keyword.delete(config, :admin_server))
    assert_raise Mix.Error, ~r/admin_board.html/, fn -> CheckAssets.run([]) end
  end

  test "servers without interactive components need no assets" do
    put_mcp_env(admin_server: MCP.DefaultAdminServer)
    assert :ok = CheckAssets.run([])
  end

  test "does not require any assets when MCP is disabled" do
    put_mcp_env(enabled: false, server: Server, admin_server: AdminServer)
    assert :ok = CheckAssets.run([])
  end
end
