defmodule Notebook.ReferenceTest do
  use GoodBaseWeb.MCPCase, async: false

  import Ecto.Query
  alias GoodBase.Authorization.RolePermission
  alias GoodBase.MCP
  alias GoodBase.Repo

  @tag timeout: 120_000
  test "legacy SDK host refreshes from the product and rechecks view access" do
    GoodBase.MCPEnv.put_mcp_servers(
      server: GoodBase.MCP.DefaultServer,
      components: [Notebook.MCP.ShowBoardTools]
    )

    Repo.query!("""
    CREATE TEMP TABLE notebook_notes (
      account_id text NOT NULL, id text NOT NULL, title text NOT NULL,
      PRIMARY KEY (account_id, id)
    )
    """)

    %{account: a, user: user, role: role} =
      member_with_custom_role(permissions: ["mcp:connect", "members:view"])

    b = account_fixture()
    account_user_fixture(user, b, :owner)
    add_note(a, "n1", "Pack samples")
    add_note(b, "n1", "Book train")

    server =
      start_supervised!({Bandit, plug: GoodBaseWeb.Endpoint, port: 0, ip: {127, 0, 0, 1}})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    client = Path.expand("../../../clients/mcp-apps/notebook/show_board", File.cwd!())

    driver =
      Port.open({:spawn_executable, System.find_executable("node")}, [
        :binary,
        :exit_status,
        line: 256,
        cd: client,
        args: ["reference.mjs"]
      ])

    endpoints =
      for account <- [a, b] do
        %{
          endpoint: "http://127.0.0.1:#{port}#{mcp_path(account)}",
          token: access_token(user, account, scope: "mcp:read")
        }
      end

    Port.command(driver, [Jason.encode!(endpoints), "\n"])
    assert next(driver) == "edit"
    add_note(a, "n2", "Call Lee")
    Port.command(driver, "ok\n")

    assert next(driver) == "restart"
    :ok = Supervisor.terminate_child(MCP.Supervisor, MCP.Runtime)
    assert {:ok, _} = Supervisor.restart_child(MCP.Supervisor, MCP.Runtime)
    Port.command(driver, "ok\n")

    assert next(driver) == "revoke"

    {1, _} =
      Repo.delete_all(
        from(p in RolePermission, where: p.role_id == ^role.id and p.permission == "members:view")
      )

    Port.command(driver, "ok\n")
    assert next(driver) == 0
  end

  # Run the product command in the database sandbox, independently of the read-only host.
  defp add_note(account, id, title) do
    Mix.Task.reenable("notebook.add")
    :ok = Mix.Task.run("notebook.add", [account.slug, id, title])
  end

  defp next(driver) do
    receive do
      {^driver, {:data, {:eol, line}}} -> line
      {^driver, {:exit_status, status}} -> status
    after
      45_000 -> flunk("Reference host did not respond")
    end
  end
end
