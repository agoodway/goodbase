# MCP tool and server modules for tests. Several servers are deliberately
# invalid: they compile, and `GoodBase.MCP.Policy.build/1` rejects them.

defmodule GoodBase.MCPFixtures.NoteTools do
  @moduledoc """
  Fixture tools. Each run sends `{:mcp_tool_ran, name, args}` to the process
  registered as `GoodBase.MCPFixtures.NoteTools` (see `observe/0`), so a test
  can tell whether a tool ran.
  """
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.Result

  @doc "Registers the calling process to receive a message whenever a fixture tool runs."
  @spec observe() :: true
  def observe, do: Process.register(self(), __MODULE__)

  @doc false
  def ran(name, args) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> send(pid, {:mcp_tool_ran, name, args})
    end
  end

  access "list_notes", scope: :read, permission: "members:view"

  tool "list_notes", "List notes" do
    annotations(readOnlyHint: true)

    run(fn args, state ->
      __MODULE__.ran("list_notes", args)
      {:ok, Result.ok(%{notes: []}), state}
    end)
  end

  access "add_note", scope: :write, permission: "members:invite"

  tool "add_note", "Add a note" do
    param(:text, :string, required: true)

    run(fn %{text: text} = args, state ->
      __MODULE__.ran("add_note", args)
      {:ok, Result.ok(%{text: text}), state}
    end)
  end
end

defmodule GoodBase.MCPFixtures.ViewTools do
  @moduledoc """
  A fixture MCP Apps view, `ui://notes/board.html`, and a tool linked to it.
  The view needs `members:view`, so a member without it cannot read it.
  """
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.Result, as: MCPResult

  access "show_board", scope: :read, permission: nil

  tool "show_board", "Show the notes board" do
    meta(%{"ui" => %{"resourceUri" => "ui://notes/board.html"}})

    run(fn _args, state ->
      {:ok, MCPResult.ok(%{notes: []}, %{"board" => "empty"}), state}
    end)
  end

  access "ui://notes/board.html", scope: :read, permission: "members:view"

  resource "ui://notes/board.html", "The notes board" do
    name("Notes board")
    mime_type("text/html;profile=mcp-app")

    read(fn %{uri: uri}, state ->
      {:ok, MCPResult.view(uri, "<!doctype html><title>Board</title>"), state}
    end)
  end
end

defmodule GoodBase.MCPFixtures.Server do
  @moduledoc false
  alias GoodBase.MCPFixtures.{NoteTools, ViewTools}

  use GoodBase.MCP.Server,
    name: "fixture",
    version: "0.0.1",
    components: [NoteTools, ViewTools]
end

defmodule GoodBase.MCPFixtures.UnruledViewTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.Result, as: MCPResult

  resource "ui://loose/view.html", "A view with no access rule" do
    mime_type("text/html;profile=mcp-app")
    read(fn %{uri: uri}, state -> {:ok, MCPResult.view(uri, "<p>x</p>"), state} end)
  end
end

defmodule GoodBase.MCPFixtures.UnruledViewServer do
  @moduledoc false
  use GoodBase.MCP.Server,
    name: "unruled-view",
    version: "0.0.1",
    components: [GoodBase.MCPFixtures.UnruledViewTools]
end

defmodule GoodBase.MCPFixtures.PlainHtmlTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  access "ui://plain/view.html", scope: :read, permission: nil

  resource "ui://plain/view.html", "A ui:// resource without the Apps MIME type" do
    mime_type("text/html")
    read(fn %{uri: uri}, state -> {:ok, %{uri: uri, text: "<p>x</p>"}, state} end)
  end
end

defmodule GoodBase.MCPFixtures.PlainHtmlServer do
  @moduledoc false
  use GoodBase.MCP.Server,
    name: "plain-html",
    version: "0.0.1",
    components: [GoodBase.MCPFixtures.PlainHtmlTools]
end

defmodule GoodBase.MCPFixtures.BrokenLinkTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.Result, as: MCPResult

  access "broken_link", scope: :read, permission: nil

  tool "broken_link", "A tool linked to a view nobody declares" do
    meta(%{"ui" => %{"resourceUri" => "ui://missing/view.html"}})
    run(fn _args, state -> {:ok, MCPResult.ok(%{}), state} end)
  end
end

defmodule GoodBase.MCPFixtures.BrokenLinkServer do
  @moduledoc false
  use GoodBase.MCP.Server,
    name: "broken-link",
    version: "0.0.1",
    components: [GoodBase.MCPFixtures.BrokenLinkTools]
end

defmodule GoodBase.MCPFixtures.UnruledTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.Result

  tool "loose", "A tool with no access rule" do
    run(fn _args, state -> {:ok, Result.ok(%{}), state} end)
  end
end

defmodule GoodBase.MCPFixtures.UnruledServer do
  @moduledoc false
  alias GoodBase.MCPFixtures.UnruledTools

  use GoodBase.MCP.Server,
    name: "unruled",
    version: "0.0.1",
    components: [UnruledTools]
end

defmodule GoodBase.MCPFixtures.DanglingTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  access "ghost", scope: :read, permission: nil
end

defmodule GoodBase.MCPFixtures.DanglingServer do
  @moduledoc false
  alias GoodBase.MCPFixtures.DanglingTools

  use GoodBase.MCP.Server,
    name: "dangling",
    version: "0.0.1",
    components: [DanglingTools]
end

defmodule GoodBase.MCPFixtures.BadPermissionTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.Result

  access "bad_permission", scope: :read, permission: "nope:nothing"

  tool "bad_permission", "A tool whose permission is not in the catalog" do
    run(fn _args, state -> {:ok, Result.ok(%{}), state} end)
  end
end

defmodule GoodBase.MCPFixtures.BadPermissionServer do
  @moduledoc false
  alias GoodBase.MCPFixtures.BadPermissionTools

  use GoodBase.MCP.Server,
    name: "bad-permission",
    version: "0.0.1",
    components: [BadPermissionTools]
end

defmodule GoodBase.MCPFixtures.InlineServer do
  @moduledoc false
  use GoodBase.MCP.Server, name: "inline", version: "0.0.1"

  alias GoodBase.MCP.Result

  tool "inline", "A tool declared in the server module" do
    run(fn _args, state -> {:ok, Result.ok(%{}), state} end)
  end
end

defmodule GoodBase.MCPFixtures.ResourceTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  resource "fixture://readme", "A resource" do
    read(fn %{uri: uri}, state -> {:ok, %{uri: uri, text: "readme"}, state} end)
  end
end

defmodule GoodBase.MCPFixtures.ResourceServer do
  @moduledoc false
  alias GoodBase.MCPFixtures.ResourceTools

  use GoodBase.MCP.Server,
    name: "resource",
    version: "0.0.1",
    components: [ResourceTools]
end

defmodule GoodBase.MCPFixtures.TemplateTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  # Arbor's generated read handler raises a type warning for a template with
  # no plain resource beside it, so this module has one of each; the policy
  # reports templates before resources.
  resource "fixture://notes", "The notes" do
    read(fn %{uri: uri}, state -> {:ok, %{uri: uri, text: "notes"}, state} end)
  end

  resource_template "fixture://notes/{id}", "A note" do
    param(:id, :string)
    read(fn %{id: id}, state -> {:ok, "note #{id}", state} end)
  end
end

defmodule GoodBase.MCPFixtures.TemplateServer do
  @moduledoc false
  alias GoodBase.MCPFixtures.TemplateTools

  use GoodBase.MCP.Server,
    name: "template",
    version: "0.0.1",
    components: [TemplateTools]
end

defmodule GoodBase.MCPFixtures.PromptTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  prompt "summarize", "Summarize the notes" do
    render(fn _args, state -> {:ok, "Summarize the notes", state} end)
  end
end

defmodule GoodBase.MCPFixtures.PromptServer do
  @moduledoc false
  alias GoodBase.MCPFixtures.PromptTools

  use GoodBase.MCP.Server,
    name: "prompt",
    version: "0.0.1",
    components: [PromptTools]
end

defmodule GoodBase.MCPFixtures.NotAServer do
  @moduledoc false
end

defmodule GoodBase.MCPFixtures.AdminTools do
  @moduledoc false
  use GoodBase.MCP.Tools

  alias GoodBase.MCP.Result

  access "admin_ping", scope: :read, superadmin: true

  tool "admin_ping", "Read-only admin tool" do
    annotations(readOnlyHint: true)
    run(fn _args, state -> {:ok, Result.ok(%{pong: true}), state} end)
  end

  access "admin_write", scope: :write, superadmin: true

  tool "admin_write", "Write admin tool" do
    param(:note, :string, required: true)
    run(fn %{note: note}, state -> {:ok, Result.ok(%{saved: note}), state} end)
  end
end

defmodule GoodBase.MCPFixtures.AdminServer do
  @moduledoc false
  alias GoodBase.MCP.AdminTools.DebugLog
  alias GoodBase.MCPFixtures.AdminTools

  use GoodBase.MCP.Server,
    admin: true,
    name: "fixture-admin",
    version: "0.0.1",
    components: [AdminTools, DebugLog]
end

defmodule GoodBase.MCPFixtures.AccountServerWithAdminTool do
  @moduledoc false
  alias GoodBase.MCPFixtures.AdminTools

  use GoodBase.MCP.Server,
    name: "mixed-account",
    version: "0.0.1",
    components: [AdminTools]
end

defmodule GoodBase.MCPFixtures.AdminServerWithAccountTool do
  @moduledoc false
  alias GoodBase.MCPFixtures.NoteTools

  use GoodBase.MCP.Server,
    admin: true,
    name: "mixed-admin",
    version: "0.0.1",
    components: [NoteTools]
end
