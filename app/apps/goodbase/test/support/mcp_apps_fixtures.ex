defmodule GoodBase.MCPAppsFixtures do
  @moduledoc """
  Shared MCP Apps v1 examples. For direct routing use `Server` or `PagedServer`.
  For the same catalog as extras use `[Board, Catalog]` with `BaseServer` or
  `PagedBaseServer` respectively. Use a read-only token to deny the first tool and view.
  `Ordinary` forces composite routing, so mount it separately.

  Use `GoodBase.MCPEnv.put_mcp_servers/1` in an `async: false` test to replace
  the default fixture server, which also declares `show_board`.
  """

  alias GoodBase.MCP.Context
  alias GoodBase.MCPFixtures.NoteTools

  @dir Path.expand("../fixtures/mcp_apps/v1", __DIR__)

  @doc "Reads a shared example with its original wire keys."
  @spec load(:board | :catalog | :clients | :results) :: map()
  def load(example) when example in [:board, :catalog, :clients, :results] do
    @dir |> Path.join("#{example}.json") |> File.read!() |> Jason.decode!()
  end

  @doc "Selects an account's current tool result until test exit. Unseeded accounts are empty."
  @spec put_result(map(), String.t()) :: :ok
  def put_result(account, key) do
    %{"content" => _} = result = Map.fetch!(load(:results), key)
    boards = Application.get_env(:goodbase, __MODULE__, %{})
    GoodBase.TestEnv.put_env_on_exit(:goodbase, __MODULE__, Map.put(boards, account.id, result))
  end

  @doc false
  def board_result do
    boards = Application.get_env(:goodbase, __MODULE__, %{})
    Map.get_lazy(boards, Context.current().scope.account.id, fn -> load(:results)["empty"] end)
  end

  # Arbor's DSL requires literal schemas, annotations and metadata.
  @doc false
  defmacro board_tool(name) do
    tool = Enum.find(load(:board)["tools"], &(&1["name"] == name))

    quote do
      @external_resource unquote(Path.join(@dir, "board.json"))
      tool unquote(name), unquote(tool["description"]) do
        input_schema(unquote(Macro.escape(tool["inputSchema"])))
        output_schema(unquote(Macro.escape(tool["outputSchema"])))
        annotations(unquote(Macro.escape(tool["annotations"])))
        meta(unquote(Macro.escape(tool["_meta"])))

        run(fn args, state ->
          NoteTools.ran(unquote(name), args)
          {:ok, GoodBase.MCPAppsFixtures.board_result(), state}
        end)
      end
    end
  end
end

defmodule GoodBase.MCPAppsFixtures.Board do
  @moduledoc false
  use GoodBase.MCP.Tools

  import GoodBase.MCPAppsFixtures, only: [board_tool: 1]

  alias GoodBase.MCP.Result, as: MCPResult

  access "show_board", scope: :read, permission: nil
  board_tool("show_board")

  access "refresh_board", scope: :read, permission: "members:view"
  board_tool("refresh_board")

  access "ui://notes/board-v1.html", scope: :read, permission: "members:view"

  resource "ui://notes/board-v1.html", "The notes board" do
    name("Notes board")
    mime_type("text/html;profile=mcp-app")

    read(fn %{uri: uri}, state ->
      ui = %{"csp" => %{"connectDomains" => [], "resourceDomains" => []}, "permissions" => %{}}
      {:ok, MCPResult.view(uri, "<!doctype html><title>Notes board</title>", ui), state}
    end)
  end
end

defmodule GoodBase.MCPAppsFixtures.Catalog do
  @moduledoc false
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.Result, as: MCPResult
  alias GoodBase.MCPAppsFixtures

  access "archive_notes", scope: :write, permission: nil

  tool "archive_notes", "Archive notes" do
    meta(%{"ui" => %{"resourceUri" => "ui://notes/archive.html"}})
    run(fn _args, state -> {:ok, MCPResult.ok(%{archived: 0}), state} end)
  end

  access "model_summary", scope: :read, permission: nil

  tool "model_summary", "Summarize notes for the model" do
    meta(%{"ui" => %{"visibility" => ["model"]}})
    run(fn _args, state -> {:ok, MCPAppsFixtures.board_result(), state} end)
  end

  access "note_count", scope: :read, permission: nil

  tool "note_count", "Count notes for the view" do
    meta(%{"ui" => %{"visibility" => ["app"]}})

    run(fn _args, state ->
      result = MCPAppsFixtures.board_result()

      case result do
        %{"structuredContent" => %{"notes" => notes}} ->
          {:ok, MCPResult.ok(%{count: length(notes)}), state}

        %{"isError" => true} ->
          {:ok, result, state}
      end
    end)
  end

  access "ui://notes/archive.html", scope: :write, permission: nil

  resource "ui://notes/archive.html", "Note archive" do
    name("Archive")
    mime_type("text/html;profile=mcp-app")

    read(fn %{uri: uri}, state ->
      {:ok, MCPResult.view(uri, "<!doctype html><title>Archive</title>"), state}
    end)
  end

  access "ui://notes/summary.html", scope: :read, permission: nil

  resource "ui://notes/summary.html", "Note summary" do
    name("Summary")
    mime_type("text/html;profile=mcp-app")

    read(fn %{uri: uri}, state ->
      {:ok, MCPResult.view(uri, "<!doctype html><title>Summary</title>"), state}
    end)
  end
end

defmodule GoodBase.MCPAppsFixtures.Ordinary do
  @moduledoc false
  use GoodBase.MCP.Tools

  access "notes://readme", kind: :resource, scope: :read, permission: nil

  resource "notes://readme", "Notes help" do
    name("Readme")
    mime_type("text/plain")
    read(fn _params, state -> {:ok, "Read the notes board.", state} end)
  end
end

defmodule GoodBase.MCPAppsFixtures.Admin do
  @moduledoc false
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.Result, as: MCPResult

  access "admin_status", scope: :read, superadmin: true

  tool "admin_status", "Show system status" do
    meta(%{"ui" => %{"resourceUri" => "ui://admin/status.html"}})
    run(fn _args, state -> {:ok, MCPResult.ok(%{status: "ready"}), state} end)
  end

  access "ui://admin/status.html", scope: :read, superadmin: true

  resource "ui://admin/status.html", "System status" do
    mime_type("text/html;profile=mcp-app")

    read(fn %{uri: uri}, state ->
      {:ok, MCPResult.view(uri, "<!doctype html><title>Status</title>"), state}
    end)
  end
end

defmodule GoodBase.MCPAppsFixtures.Server do
  @moduledoc false
  alias GoodBase.MCPAppsFixtures.{Board, Catalog}

  use GoodBase.MCP.Server, name: "apps", version: "1.0", components: [Board, Catalog]
end

defmodule GoodBase.MCPAppsFixtures.PagedServer do
  @moduledoc false
  alias GoodBase.MCPAppsFixtures.{Board, Catalog}

  use GoodBase.MCP.Server,
    name: "apps",
    version: "1.0",
    page_size: 1,
    components: [Board, Catalog]
end

defmodule GoodBase.MCPAppsFixtures.BaseServer do
  @moduledoc false
  use GoodBase.MCP.Server, name: "apps", version: "1.0"
end

defmodule GoodBase.MCPAppsFixtures.PagedBaseServer do
  @moduledoc false
  use GoodBase.MCP.Server, name: "apps", version: "1.0", page_size: 1
end

defmodule GoodBase.MCPAppsFixtures.AdminServer do
  @moduledoc false
  use GoodBase.MCP.Server,
    admin: true,
    name: "apps-admin",
    version: "1.0",
    components: [GoodBase.MCPAppsFixtures.Admin]
end
