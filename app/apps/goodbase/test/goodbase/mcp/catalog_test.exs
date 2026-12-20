defmodule GoodBase.MCP.CatalogTest do
  use ExUnit.Case, async: true

  @moduletag :mcp

  alias Arbor.MCP.Apps
  alias Arbor.MCP.Server.DSL.Builder
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.{Catalog, Context}

  @uri "ui://notes/board.html"
  @board Builder.resource(@uri, "Board", mime_type: Apps.mime_type())
  @other %{"example.org/hint" => %{compact: true}}
  @show Builder.tool("show", "Show notes",
          output_schema: %{type: "object"},
          annotations: %{readOnlyHint: true},
          meta: Map.merge(@other, %{"ui" => %{"resourceUri" => @uri}, "ui/resourceUri" => @uri})
        )
  @refresh Builder.tool("refresh", "Refresh notes",
             meta: %{"ui" => %{"resourceUri" => @uri, "visibility" => ["app"]}}
           )
  @helper Builder.tool("helper", "Helper", meta: %{ui: %{visibility: ["app"]}})
  @read Rule.new("mcp", :read, nil)
  @restricted Rule.new("mcp", :read, "members:view")
  @rules %{"show" => @read, "refresh" => @read, "helper" => @read, @uri => @restricted}
  @member %Context{
    scope: %Scope{permissions: MapSet.new(["members:view"])},
    oauth_scopes: ["mcp:read"]
  }
  @limited %Context{scope: %Scope{permissions: MapSet.new()}, oauth_scopes: ["mcp:read"]}

  test "compatible hosts see authorized views, linked tools and standalone app helpers" do
    tools = [@show, @helper, @refresh]

    helper = %{@helper | _meta: %{"ui" => %{"visibility" => ["app"]}}}

    for era <- [:legacy, :modern] do
      assert {:ok, catalog} =
               Catalog.select(tools, [@board], @rules, @member, Apps.put_capability(), era)

      assert catalog.resources == [@board]
      assert catalog.tools == [helper, @refresh, @show]
    end

    assert {:ok, restricted} =
             Catalog.select(tools, [@board], @rules, @limited, Apps.put_capability())

    assert restricted.resources == []
    assert restricted.tools == [helper, %{@show | _meta: @other}]
  end

  test "text and incompatible hosts get the model fallback and ordinary resources only" do
    wrong_mime = %{"extensions" => %{Apps.identifier() => %{"mimeTypes" => ["text/html"]}}}

    report =
      Builder.resource("report://summary", "Summary", mime_type: "text/plain", meta: @other)

    rules = Map.put(@rules, report.uri, @read)

    for capabilities <- [%{}, wrong_mime] do
      assert {:ok, catalog} =
               Catalog.select(
                 [@show, @refresh, @helper],
                 [@board, report],
                 rules,
                 @member,
                 capabilities
               )

      assert catalog == %{tools: [%{@show | _meta: @other}], resources: [report]}
    end
  end

  test "an unavailable view removes even an alias-only link without widening model-only visibility" do
    ui = %{"visibility" => ["model"], "futureField" => "keep"}
    model = %{@show | _meta: %{"ui" => ui, "ui/resourceUri" => @uri}}
    app = %{@refresh | _meta: %{"ui" => %{"visibility" => ["app"]}, "ui/resourceUri" => @uri}}

    assert {:ok, catalog} =
             Catalog.select([model, app], [@board], @rules, @limited, Apps.put_capability())

    assert catalog.tools == [%{model | _meta: %{"ui" => ui}}]

    assert {:ok, text} = Catalog.select([model, app], [@board], @rules, @member, %{})
    assert text.tools == [Map.delete(model, :_meta)]
  end

  test "a readable view does not grant its tool, and write does not imply read" do
    rules = %{@rules | "show" => @restricted, @uri => @read}
    write_only = %{@member | oauth_scopes: ["mcp:write"]}

    assert {:ok, %{tools: [], resources: [@board]}} =
             Catalog.select([@show], [@board], rules, @limited, Apps.put_capability())

    assert {:ok, %{tools: [], resources: []}} =
             Catalog.select([@show], [@board], rules, write_only, Apps.put_capability())
  end

  test "ordinary resources use the matching rule and unruled entries stay hidden" do
    summary = Builder.resource("report://notes/42", nil, [])
    private = Builder.resource("report://notes/private", nil, [])
    unknown = Builder.resource("report://other", nil, [])
    plain = Builder.tool("list", nil, [])
    rules = %{"report://notes/{id}" => @read, private.uri => @restricted, plain.name => @read}

    assert {:ok, catalog} =
             Catalog.select([@show, plain], [private, unknown, summary], rules, @limited, %{})

    assert catalog == %{tools: [plain], resources: [summary]}
  end

  test "denied leading items do not consume a page or disturb tool name and URI order" do
    denied = Builder.tool("a_denied", nil, [])
    hidden = Builder.resource("ui://a/hidden", nil, mime_type: Apps.mime_type())
    last = Builder.resource("ui://z/last", nil, name: "A", mime_type: Apps.mime_type())

    rules =
      Map.merge(@rules, %{
        denied.name => @restricted,
        hidden.uri => @restricted,
        @uri => @read,
        last.uri => @read
      })

    assert {:ok, catalog} =
             Catalog.select(
               [@show, denied, @refresh],
               [last, hidden, @board],
               rules,
               @limited,
               Apps.put_capability()
             )

    for {items, first, second} <- [
          {catalog.tools, @refresh, @show},
          {catalog.resources, @board, last}
        ] do
      assert {:ok, [^first], cursor, nil} = Builder.list_page(items, nil, 1, nil)
      assert {:ok, [^second], nil, nil} = Builder.list_page(items, cursor, 1, nil)
    end
  end

  test "conflicting resource aliases return Arbor's error before fallback" do
    invalid = put_in(@show, [:_meta, "ui/resourceUri"], "ui://notes/other.html")

    assert {:error, {:invalid_app_field, "ui/resourceUri"}} =
             Catalog.select([invalid], [@board], @rules, @limited, %{})
  end
end
