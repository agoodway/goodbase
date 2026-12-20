defmodule GoodBase.MCP.ExtensibilityTest do
  use ExUnit.Case, async: false
  @moduletag :mcp
  alias GoodBase.MCP
  alias GoodBase.MCP.Policy

  defmodule Content do
    use GoodBase.MCP.Tools
    access "report://all", kind: :resource, scope: :read, permission: nil

    resource "report://all", "Reports" do
      read(fn _, state -> {:ok, "reports", state} end)
    end

    access "prompt:summary", kind: :prompt, scope: :read, permission: nil

    prompt "summary", "Summarize" do
      render(fn _, state -> {:ok, "summary", state} end)
    end

    access "report://notes/{id}", kind: :resource_template, scope: :read, permission: nil

    resource_template "report://notes/{id}", "Notes" do
      param(:id, :string)
      read(fn %{id: id}, state -> {:ok, id, state} end)
    end
  end

  defmodule AdminTools do
    use GoodBase.MCP.Tools
    access "reports_status", scope: :read, superadmin: true

    tool "reports_status", "Report health" do
      run(fn _, state -> {:ok, MCP.Result.ok(%{ready: true}), state} end)
    end
  end

  test "admin components compose without changing the account server" do
    GoodBase.MCPEnv.put_mcp_env(
      admin_server: :composite,
      admin_components: [AdminTools],
      request_timeout_ms: 4321
    )

    assert {:ok, {_, children}} = MCP.Supervisor.init([])
    assert Policy.rules(:admin)["reports_status"].superadmin
    refute Map.has_key?(Policy.rules(), "reports_status")
    assert Enum.any?(children, &(&1.id == MCP.AdminRuntime))
  end

  test "duplicate skills across configured directories fail at startup" do
    directory = Path.expand("../../support/skills", __DIR__)
    GoodBase.MCPEnv.put_mcp_env(skills: [directory, directory])
    assert_raise ArgumentError, ~r/duplicate skill/, fn -> MCP.Supervisor.init([]) end
  end

  test "registered non-tool methods require matching scopes and names" do
    assert {:ok, rules} = Policy.build(MCP.DefaultServer, :account, [Content])

    for request <- [
          %{"method" => "prompts/get", "params" => %{"name" => "summary"}},
          %{"method" => "resources/read", "params" => %{"uri" => "report://notes/42"}}
        ] do
      assert :ok = Policy.authorize_methods(rules, request)
      assert {:error, ["mcp:read"]} = Policy.authorize_scopes(rules, request, ["mcp:write"])
    end

    assert {:error, [_]} =
             Policy.authorize_methods(rules, %{
               "method" => "prompts/get",
               "params" => %{"name" => "other"}
             })
  end
end
