defmodule GoodBase.MCP.DeclarationsTest.Panel do
  @moduledoc false

  def declarations do
    %{
      server_extensions: %{
        "example.org/notes" => %{
          value: %{"listTool" => "list_notes", "addTool" => "add_note"},
          requires: ["list_notes", "add_note"]
        }
      },
      tool_meta: %{"show_board" => %{"example.org/panel" => %{"launch" => true}}},
      resource_meta: %{"ui://notes/board.html" => %{"example.org/panel" => %{"mode" => "wide"}}}
    }
  end
end

defmodule GoodBase.MCP.DeclarationsTest do
  use ExUnit.Case, async: true

  @moduletag :mcp

  alias Arbor.MCP.Apps
  alias GoodBase.MCP.{Declarations, Result}
  alias GoodBase.MCP.DeclarationsTest.Panel
  alias GoodBase.MCPFixtures.Server

  @uri "ui://notes/board.html"
  @key "org.example.alt/badge"
  @static %{value: %{}, requires: []}

  setup do
    info = Server.__mcp_dsl_component__()
    tools = Enum.map(info.tools, & &1.definition)
    resources = Enum.map(info.resources, & &1.definition)
    tool = Enum.find(tools, &(&1.name == "show_board")) |> Jason.encode!() |> Jason.decode!()
    [item] = Result.view(@uri, "<main>Notes</main>", %{"prefersBorder" => false}).contents
    %{catalog: %{tools: tools, resources: resources}, tool: tool, item: item}
  end

  def declarations, do: Process.get(__MODULE__, %{})

  test "an empty provider or no registrations leaves both wire items alone", ctx do
    for providers <- [[], [__MODULE__]] do
      compiled = Declarations.compile!(:account, providers, ctx.catalog)
      assert Declarations.extensions(compiled, MapSet.new()) == %{}
      assert Declarations.decorate_tool(ctx.tool, compiled) == {:ok, ctx.tool}
      assert Declarations.decorate_content(ctx.item, compiled) == {:ok, ctx.item}
    end
  end

  test "independent providers add siblings without changing UI policy or other fields", ctx do
    Process.put(__MODULE__, %{
      tool_meta: %{"show_board" => %{@key => [nil, 1, "new"]}},
      resource_meta: %{@uri => %{@key => false}}
    })

    compiled = Declarations.compile!(:account, [Panel, __MODULE__], ctx.catalog)
    Process.delete(__MODULE__)
    tool = put_in(ctx.tool, ["_meta", "existing"], true)
    item = put_in(ctx.item, ["_meta", "existing"], "original")

    assert {:ok, decorated} = Declarations.decorate_tool(tool, compiled)
    assert Map.delete(decorated, "_meta") == Map.delete(tool, "_meta")

    assert decorated["_meta"] == %{
             "ui" => %{"resourceUri" => @uri},
             "existing" => true,
             "example.org/panel" => %{"launch" => true},
             @key => [nil, 1, "new"]
           }

    assert {:ok, content} = Declarations.decorate_content(item, compiled)
    assert Map.delete(content, "_meta") == Map.delete(item, "_meta")

    assert content["_meta"] == %{
             "ui" => %{"prefersBorder" => false},
             "existing" => "original",
             "example.org/panel" => %{"mode" => "wide"},
             @key => false
           }
  end

  test "discovery requires every dependency, independently of the UI tool", ctx do
    Process.put(__MODULE__, %{server_extensions: %{"example/status" => @static}})
    compiled = Declarations.compile!(:admin, [Panel, __MODULE__], ctx.catalog)

    for names <- [[], ["list_notes"], ["add_note", "show_board"]] do
      assert Declarations.extensions(compiled, MapSet.new(names)) == %{"example/status" => %{}}
    end

    assert Declarations.extensions(compiled, MapSet.new(~w(list_notes add_note))) == %{
             "example/status" => %{},
             "example.org/notes" => %{"listTool" => "list_notes", "addTool" => "add_note"}
           }
  end

  test "unlinked fallbacks and unmatched descriptors get no additions", ctx do
    compiled = Declarations.compile!(:account, [Panel], ctx.catalog)
    {:ok, [fallback]} = Apps.tools_for_client([ctx.tool], %{})
    model_only = put_in(ctx.tool, ["_meta", "ui"], %{"visibility" => ["model"]})

    for tool <- [fallback, model_only, %{ctx.tool | "name" => "other"}] do
      assert Declarations.decorate_tool(tool, compiled) == {:ok, tool}
    end

    for item <- [
          %{ctx.item | "uri" => "ui://other/app"},
          Map.delete(ctx.item, "text"),
          %{"error" => %{}}
        ] do
      assert Declarations.decorate_content(item, compiled) == {:ok, item}
    end
  end

  test "accepts the legacy link and blob content without prior metadata", ctx do
    legacy = %{ctx.tool | "_meta" => %{"ui/resourceUri" => @uri}}

    compiled =
      Declarations.compile!(:account, [Panel], %{
        ctx.catalog
        | tools: [legacy | Enum.reject(ctx.catalog.tools, &(&1.name == "show_board"))]
      })

    {:ok, blob} = Apps.blob(@uri, Base.encode64("<main/>"))

    assert {:ok, %{"_meta" => %{"example.org/panel" => %{"launch" => true}}}} =
             Declarations.decorate_tool(legacy, compiled)

    assert {:ok, %{"_meta" => %{"example.org/panel" => %{"mode" => "wide"}}}} =
             Declarations.decorate_content(blob, compiled)
  end

  test "a dynamic content collision fails only that read, even for a null value", ctx do
    compiled = Declarations.compile!(:account, [Panel], ctx.catalog)
    collision = put_in(ctx.item, ["_meta", "example.org/panel"], nil)

    assert {:error, {:duplicate_meta, @uri, "example.org/panel"}} =
             Declarations.decorate_content(collision, compiled)

    assert {:ok, %{"_meta" => %{"example.org/panel" => %{"mode" => "wide"}}}} =
             Declarations.decorate_content(ctx.item, compiled)
  end

  test "rejects missing providers, unknown fields and malformed declaration maps", ctx do
    for provider <- [MissingProvider, Server] do
      assert_raise ArgumentError, ~r/admin.*#{inspect(provider)}.*declarations/, fn ->
        Declarations.compile!(:admin, [provider], ctx.catalog)
      end
    end

    for data <- [nil, [], %{tool_meta: []}, %{access: %{}}, %{handlers: %{}}, %{schemas: %{}}] do
      assert_invalid(ctx.catalog, data, "DeclarationsTest")
    end
  end

  test "equivalent wire and DSL bindings compile to exactly the same three maps", ctx do
    dsl = Enum.find(ctx.catalog.tools, &(&1.name == "show_board"))

    for bindings <- [[], [ctx.tool], [dsl, ctx.tool]] do
      Process.put(__MODULE__, Map.put(Panel.declarations(), :tool_bindings, bindings))
      assert Declarations.compile!(:account, [__MODULE__], ctx.catalog) == Panel.declarations()
    end

    stale = put_in(ctx.tool, ["_meta", "ui", "resourceUri"], "ui://other/board")

    for bindings <- [[stale, dsl], [dsl, stale]] do
      assert_invalid(ctx.catalog, %{tool_bindings: bindings}, "show_board")
    end
  end

  test "bindings must be a list of mounted descriptors", ctx do
    for bindings <- [nil, %{}, [ctx.tool | 1], ["show_board"], [%{}], [&self/0]] do
      assert_invalid(ctx.catalog, %{tool_bindings: bindings}, "tool_bindings")
    end

    assert_invalid(ctx.catalog, %{tool_bindings: [%{name: "absent"}]}, "absent")
  end

  test "metadata targets must exist and refer to Apps views", ctx do
    catalog =
      update_in(
        ctx.catalog,
        [:resources],
        &[%{uri: "file:///notes", mimeType: "text/plain"} | &1]
      )

    for name <- ["missing", "list_notes"] do
      assert_invalid(catalog, %{tool_meta: %{name => %{@key => true}}}, name)
    end

    for uri <- ["ui://missing/app", "file:///notes"] do
      assert_invalid(catalog, %{resource_meta: %{uri => %{@key => true}}}, uri)
    end

    assert_invalid(
      %{catalog | resources: []},
      %{tool_meta: %{"show_board" => %{@key => true}}},
      "show_board"
    )
  end

  test "capabilities require an object and an explicit list of known tool names", ctx do
    for entry <- [
          %{value: %{}},
          %{@static | value: []},
          %{@static | requires: nil},
          %{@static | requires: ["list_notes" | 2]},
          Map.put(@static, :handler, "other")
        ] do
      assert_invalid(ctx.catalog, %{server_extensions: %{@key => entry}}, @key)
    end

    bad = %{@static | requires: ["list_notes", "missing"]}
    assert_invalid(ctx.catalog, %{server_extensions: %{@key => bad}}, "missing")
  end

  test "rejects duplicate IDs and metadata from another provider or the catalog", ctx do
    for {field, entries} <- Panel.declarations() do
      Process.put(__MODULE__, %{field => entries})

      assert_raise ArgumentError, ~r/account.*duplicate/, fn ->
        Declarations.compile!(:account, [Panel, __MODULE__], ctx.catalog)
      end
    end

    base = Map.put(ctx.catalog, :extensions, %{@key => %{}})
    assert_invalid(base, %{server_extensions: %{@key => @static}}, "duplicate")
    tool = put_in(ctx.tool, ["_meta", @key], false)

    assert_invalid(
      %{ctx.catalog | tools: [tool]},
      %{tool_meta: %{"show_board" => %{@key => true}}},
      "duplicate"
    )
  end

  test "rejects policy changes and malformed or reserved namespaces", ctx do
    for key <- [
          "ui",
          "ui/resourceUri",
          "ui/csp",
          "inputSchema",
          "access",
          "handler",
          "traceparent",
          "io.modelcontextprotocol/ui",
          "dev.mcp.extra/hint",
          "bad prefix/id",
          "example/id\n",
          "x/y/z",
          :atom
        ] do
      assert_invalid(ctx.catalog, %{tool_meta: %{"show_board" => %{key => %{}}}}, "show_board")
      assert_invalid(ctx.catalog, %{resource_meta: %{@uri => %{key => %{}}}}, @uri)
      assert_invalid(ctx.catalog, %{server_extensions: %{key => @static}}, "namespace")
    end
  end

  test "rejects non-JSON terms even inside lists and objects", ctx do
    for value <- [:atom, %{atom: 1}, {1, 2}, <<255>>, [1 | 2], Date.utc_today(), &self/0] do
      nested = %{"nested" => [value]}
      assert_invalid(ctx.catalog, %{resource_meta: %{@uri => %{@key => nested}}}, "JSON")

      assert_invalid(
        ctx.catalog,
        %{server_extensions: %{@key => %{@static | value: nested}}},
        "JSON"
      )
    end
  end

  defp assert_invalid(catalog, data, fragment) do
    Process.put(__MODULE__, data)

    error =
      assert_raise ArgumentError, fn -> Declarations.compile!(:admin, [__MODULE__], catalog) end

    assert error.message =~ "admin"
    assert error.message =~ fragment
  end
end
