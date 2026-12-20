defmodule GoodBase.MCP.SupervisorTest do
  # Not async: these tests change global application env and :persistent_term.
  use ExUnit.Case, async: false

  @moduletag :mcp

  import GoodBase.MCPEnv

  alias GoodBase.AccountProfiles.Query
  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.Policy

  test "with no override the test env serves the default server" do
    put_extra_mcp_components([])
    assert GoodBase.MCP.server() == GoodBase.MCP.DefaultServer

    assert Policy.rules() ==
             Map.new(
               ["whoami" | Query.account_actions()],
               &{&1, %Rule{scope: "mcp:read", permission: nil, service_account: true}}
             )
  end

  test "put_mcp_server/1 restarts the runtime on the given server and stores its rules" do
    runtime = Process.whereis(GoodBase.MCP.Runtime)

    put_mcp_server(GoodBase.MCPFixtures.Server)

    assert GoodBase.MCP.server() == GoodBase.MCPFixtures.Server
    assert %{"list_notes" => _, "add_note" => _, "whoami" => _} = Policy.rules()
    assert restarted = Process.whereis(GoodBase.MCP.Runtime)
    assert restarted != runtime
  end

  test "the running app has its MCP processes" do
    assert Process.whereis(GoodBase.MCP.Supervisor)
    assert Process.whereis(GoodBase.MCP.Runtime)
  end

  test "rules/0 raises when no server has stored its rules" do
    stored = Policy.rules()
    on_exit(fn -> Policy.store(stored) end)
    :persistent_term.erase({Policy, :rules})

    assert_raise RuntimeError, ~r/GoodBase.MCP.Supervisor/, fn -> Policy.rules() end
  end

  test "init/1 raises naming the config key when the server is invalid" do
    put_mcp_env(server: GoodBase.MCPFixtures.NotAServer)

    assert_raise ArgumentError, ~r/config :goodbase, GoodBase.MCP, server:.*NotAServer/s, fn ->
      GoodBase.MCP.Supervisor.init([])
    end
  end

  test "init/1 raises with the policy error for an unruled tool" do
    put_mcp_env(server: GoodBase.MCPFixtures.UnruledServer)
    assert_raise ArgumentError, ~r/loose/, fn -> GoodBase.MCP.Supervisor.init([]) end
  end

  @tag :tmp_dir
  test "init/1 raises naming the config key when a skill is invalid", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "broken"))
    File.write!(Path.join([dir, "broken", "SKILL.md"]), "no frontmatter\n")
    put_mcp_env(skills: dir)

    assert_raise ArgumentError, ~r/invalid MCP skill .*broken.*skills:/s, fn ->
      GoodBase.MCP.Supervisor.init([])
    end
  end

  test "skills are added again when the runtime restarts" do
    put_mcp_skills(Path.expand("../../support/skills", __DIR__))
    runtime = Process.whereis(GoodBase.MCP.Runtime)
    ref = Process.monitor(runtime)

    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}

    # remove_skill/2 answers {:error, :not_found} until the skill is back.
    assert eventually(fn ->
             Arbor.MCP.Server.remove_skill(GoodBase.MCP.Runtime, "skill://release-notes/SKILL.md") ==
               :ok
           end)
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  test "init/1 stores the server's rules and returns the runtime child" do
    put_mcp_env(server: GoodBase.MCPFixtures.Server)
    assert {:ok, {_flags, [_runtime]}} = GoodBase.MCP.Supervisor.init([])

    assert %{"list_notes" => %Rule{scope: "mcp:read"}, "add_note" => %Rule{scope: "mcp:write"}} =
             Policy.rules()
  end

  test "with admin_server unset, AdminRuntime is not started and admin rules are cleared" do
    refute Process.whereis(GoodBase.MCP.AdminRuntime)
    assert_raise RuntimeError, ~r/GoodBase.MCP.Supervisor/, fn -> Policy.rules(:admin) end
  end

  test "put_admin_mcp_server/1 starts AdminRuntime and stores admin rules" do
    put_admin_mcp_server(GoodBase.MCP.DefaultAdminServer)

    assert Process.whereis(GoodBase.MCP.AdminRuntime)

    assert %{
             "whoami" => %Rule{scope: "mcp:read", superadmin: true},
             "list_debug_log_entries" => %Rule{scope: "mcp:read", superadmin: true}
           } = Policy.rules(:admin)
  end

  test "init/1 raises naming admin_server: when admin_server is invalid" do
    put_mcp_env(admin_server: GoodBase.MCPFixtures.Server)

    assert_raise ArgumentError, ~r/config :goodbase, GoodBase.MCP, admin_server:/, fn ->
      GoodBase.MCP.Supervisor.init([])
    end
  end
end
