defmodule GoodBase.MCP.AccountExposureTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures

  alias Arbor.MCP.Apps
  alias GoodBase.AccountProfiles.{MCPOperations, Override}
  alias GoodBase.Accounts.Scope
  alias GoodBase.{MCP, MCPAppsFixtures, MCPEnv, Usage}
  alias GoodBase.MCP.{Catalog, Context, Policy}

  @moduletag :mcp
  @uri "ui://notes/board-v1.html"

  setup do
    MCPEnv.put_mcp_server(MCPAppsFixtures.PagedServer)
    account = account_fixture()
    scope = %Scope{account: account, permissions: MapSet.new(["members:view"])}
    %{ctx: %Context{scope: scope, oauth_scopes: ["mcp:read", "mcp:write"]}, id: account.id}
  end

  defp override(id, key, value) do
    Repo.insert!(%Override{account_id: id, key: key, value: %{"value" => value}})
  end

  defp call(name, id), do: %{"method" => "tools/call", "params" => %{"name" => name}, "id" => id}

  defp catalog(ctx) do
    defs = MCP.Server.catalog(MCP.server(), MCP.components())

    {:ok, result} =
      Catalog.select(defs.tools, defs.resources, Policy.rules(), ctx, Apps.put_capability())

    result
  end

  test "rechecks the same caller before paging, mixed batch and guessed names", %{
    ctx: ctx,
    id: id
  } do
    override(id, "api", "deny")
    assert Enum.any?(catalog(ctx).tools, &(&1.name == "archive_notes"))
    override(id, "mcp", "read_only")
    refute Enum.any?(catalog(ctx).tools, &(&1.name == "archive_notes"))
    refute Enum.any?(MCP.tools(ctx.scope), &(&1.name == "archive_notes"))
    batch = %{"_json" => [call("whoami", 1), call("archive_notes", 2), call("archive_notes", 3)]}

    assert {:error, [%{id: 2}, %{id: 3}]} =
             Policy.authorize_calls(Policy.rules(), batch, ctx.scope)

    assert {:error, [%{id: 4}]} =
             Policy.authorize_calls(Policy.rules(), call("archive_notes", 4), ctx.scope)

    assert :ok = Policy.authorize_calls(Policy.rules(), call("whoami", 5), ctx.scope)
    assert {:ok, %{current: 0}} = Usage.status(id, "usage.mcp", DateTime.utc_now())
  end

  test "shared views survive one disabled link and disappear with their final tool", %{
    ctx: ctx,
    id: id
  } do
    override(id, "mcp.operation.show_board", "deny")
    assert Enum.any?(catalog(ctx).resources, &(&1.uri == @uri))
    override(id, "mcp.operation.refresh_board", "deny")
    refute Enum.any?(catalog(ctx).resources, &(&1.uri == @uri))

    assert {:error, [_]} =
             Policy.authorize_calls(
               Policy.rules(),
               %{"method" => "resources/read", "params" => %{"uri" => @uri}},
               ctx.scope
             )
  end

  test "content follows its permission group and skills follow the MCP surface", %{
    ctx: ctx,
    id: id
  } do
    keys = ["notes://index", "notes://items/{id}", "prompt:summary"]

    rules =
      Map.new(
        keys,
        &{&1, %GoodBase.Authorization.Rule{scope: "mcp:read", permission: "members:view"}}
      )

    content = [
      %{"method" => "resources/read", "params" => %{"uri" => "notes://index"}},
      %{"method" => "resources/read", "params" => %{"uri" => "notes://items/42"}},
      %{"method" => "prompts/get", "params" => %{"name" => "summary"}}
    ]

    skills = [
      %{"method" => "skills/list"},
      %{"method" => "skills/get", "params" => %{"name" => "notes"}},
      %{"method" => "resources/read", "params" => %{"uri" => "skill://notes/file"}},
      %{"method" => "resources/directory/read", "params" => %{"uri" => "skill://notes"}}
    ]

    assert :ok = Policy.authorize_permissions(rules, %{"_json" => content ++ skills}, ctx.scope)
    group = override(id, "mcp.group.members", "deny")
    for key <- keys, do: refute(Policy.callable?(rules, key, ctx))

    assert {:error, [_, _, _]} =
             Policy.authorize_permissions(rules, %{"_json" => content ++ skills}, ctx.scope)

    Repo.delete!(group)
    override(id, "mcp", "deny")
    for key <- keys, do: refute(Policy.callable?(rules, key, ctx))

    assert {:error, [_, _, _, _]} =
             Policy.authorize_permissions(rules, %{"_json" => skills}, ctx.scope)
  end

  test "only actual account dispatch consumes capacity", %{ctx: ctx, id: id} do
    override(id, "usage.mcp", 1)

    request = %{
      method: "tools/call",
      params: %{"name" => "whoami"},
      context: %{application_context: ctx}
    }

    next = fn _ -> {:ok, %{}} end
    for _ <- 1..2, do: assert(Policy.callable?(Policy.rules(), "whoami", ctx))
    assert {:ok, _} = MCPOperations.call(request, next, MCP.Runtime)
    assert {:error, %{"code" => -32_003}} = MCPOperations.call(request, next, MCP.Runtime)
    assert {:ok, _} = MCPOperations.call(request, next, MCP.AdminRuntime)
    assert {:ok, %{current: 1}} = Usage.status(id, "usage.mcp", DateTime.utc_now())
  end

  test "disabled deployments offer no tool descriptors" do
    MCPEnv.put_mcp_env(enabled: false)
    assert [] = MCPOperations.operations()
  end
end
