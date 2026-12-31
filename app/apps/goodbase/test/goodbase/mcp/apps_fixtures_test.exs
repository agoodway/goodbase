defmodule GoodBase.MCPAppsFixturesTest do
  use ExUnit.Case, async: false

  @moduletag :mcp

  alias Arbor.MCP.Apps
  alias Arbor.MCP.Content.SchemaPolicy
  alias GoodBase.MCP.{Policy, Result}
  alias GoodBase.MCPAppsFixtures, as: Fixtures

  test "the browser examples describe the same tools, views and rules as both server setups" do
    board = Fixtures.load(:board)
    catalog = Fixtures.load(:catalog)
    parity = catalog["parity"]

    for {component, example} <- [{Fixtures.Board, board}, {Fixtures.Catalog, parity}] do
      declarations = component.__mcp_dsl_component__()
      assert definitions(declarations.tools) == example["tools"]
      assert definitions(declarations.resources) == example["resources"]
      assert :ok = Apps.validate_catalog(example["tools"], example["resources"])
    end

    expected = Map.merge(board["access"], parity["access"])

    for {server, base} <- [
          {Fixtures.Server, Fixtures.BaseServer},
          {Fixtures.PagedServer, Fixtures.PagedBaseServer}
        ] do
      assert {:ok, rules} = Policy.build(server)
      assert {:ok, ^rules} = Policy.build(base, :account, [Fixtures.Board, Fixtures.Catalog])

      assert Map.new(Map.delete(rules, "whoami"), fn {name, rule} ->
               {name, %{"scope" => rule.scope, "permission" => rule.permission}}
             end) == expected

      assert Enum.all?(server.__mcp_dsl_component__().resources, &Policy.ui_resource?(&1.id))
    end

    assert definitions(Fixtures.Ordinary.__mcp_dsl_component__().resources) == [
             catalog["ordinary"]
           ]
  end

  test "both tools accept the shared input and return text and schema-valid notes without view data" do
    board = Fixtures.load(:board)
    results = Fixtures.load(:results)

    for tool <- board["tools"] do
      assert :ok = SchemaPolicy.validate(board["arguments"], tool["inputSchema"])
      assert {:error, _} = SchemaPolicy.validate(%{"account" => "B"}, tool["inputSchema"])

      for key <- ~w(accountA accountB updatedA empty) do
        result = Map.fetch!(results, key)
        notes = result["structuredContent"]["notes"]
        assert :ok = SchemaPolicy.validate(result["structuredContent"], tool["outputSchema"])
        assert [%{"type" => "text", "text" => text}] = result["content"]
        for note <- notes, do: assert(text =~ note["title"])
        if notes == [], do: assert(text =~ "No notes")

        refute Jason.encode!(Map.delete(result, "_meta")) =~
                 result["_meta"]["example.org/sentinel"]
      end
    end
  end

  defp definitions(entries) do
    Enum.map(entries, &Result.jsonable(&1.definition))
  end
end
