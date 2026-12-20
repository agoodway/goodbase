defmodule GoodBaseWeb.MCPLive do
  @moduledoc """
  How to connect an AI agent to the current account's MCP endpoint.

  Needs `mcp:connect`. Shows the endpoint URL, setup snippets for common
  clients, the server's tools with the scope and permission each needs and
  whether the member may call it, and the OAuth clients the member connected
  to this account, each of which they can revoke.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Grants
  alias GoodBaseWeb.Format

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "mcp:connect"}}

  @impl true
  def mount(_params, _session, socket) do
    account = socket.assigns.current_account
    url = Oauth.account_mcp_url(account.slug)

    {:ok,
     socket
     |> assign(
       active_nav: :mcp,
       page_title: "MCP",
       breadcrumbs: [%{label: "MCP"}],
       url: url,
       snippets: snippets(account.slug, url),
       revoke_grant: nil
     )
     |> load()}
  end

  defp load(socket) do
    scope = socket.assigns.current_scope

    assign(socket,
      tools: GoodBase.MCP.tools(scope),
      grants: Grants.list(scope)
    )
  end

  @impl true
  def handle_event("ask_revoke", %{"id" => id}, socket) when is_binary(id) do
    {:noreply,
     assign(socket, :revoke_grant, Enum.find(socket.assigns.grants, &(&1.client_id == id)))}
  end

  def handle_event("cancel_revoke", _params, socket) do
    {:noreply, assign(socket, :revoke_grant, nil)}
  end

  def handle_event("revoke", %{"id" => id}, socket) when is_binary(id) do
    socket = assign(socket, :revoke_grant, nil)

    case Grants.revoke(socket.assigns.current_scope, id) do
      :ok -> {:noreply, socket |> load() |> put_flash(:info, "Access revoked.")}
      {:error, :not_found} -> {:noreply, socket |> load() |> put_flash(:error, "App not found.")}
    end
  end

  # Forged or malformed events end here.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp snippets(slug, url) do
    %{
      cursor: pretty(%{"mcpServers" => %{slug => %{"url" => url}}}),
      vscode: pretty(%{"servers" => %{slug => %{"type" => "http", "url" => url}}}),
      amp: pretty(%{"amp.mcpServers" => %{slug => %{"url" => url}}}),
      api_key:
        pretty(%{
          "mcpServers" => %{
            slug => %{
              "url" => url,
              "headers" => %{"Authorization" => "Bearer <service account API key>"}
            }
          }
        })
    }
  end

  defp pretty(map), do: Jason.encode!(map, pretty: true)

  defp access_label(scopes) do
    case Enum.sort(scopes) do
      ["mcp:read"] -> "Read"
      ["mcp:write"] -> "Write"
      ["mcp:read", "mcp:write"] -> "Read and write"
      _other -> "None"
    end
  end

  defp kind_label("mcp:read"), do: "Read"
  defp kind_label("mcp:write"), do: "Write"
  defp kind_label(scope), do: scope

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        can_view_services?:
          not Scope.impersonating?(assigns.current_scope) and
            Authorization.can?(assigns.current_scope, "service_accounts:view")
      )

    ~H"""
    <div id="mcp-page" class="space-y-6">
      <.header icon="hero-cpu-chip">
        MCP
        <:subtitle>
          Connect AI agents to {@current_account.name}. They act as you, with your roles.
        </:subtitle>
      </.header>

      <.panel id="mcp-endpoint" title="Server URL" icon="hero-link">
        <div class="flex items-start gap-2">
          <div class="min-w-0 flex-1">
            <.input
              id="mcp-url"
              name="mcp_url"
              value={@url}
              readonly
              aria-label="MCP server URL"
              class="ui-input font-mono"
            />
          </div>
          <.copy_button id="copy-mcp-url" value={@url} label="Copy the server URL" class="mt-2" />
        </div>
        <p class="mt-3 text-sm text-muted">
          Agents sign in through this app with OAuth when they first connect, and you choose
          what they may do. For a script, use an API key or OAuth client of a
          <.text_link
            :if={@can_view_services?}
            id="mcp-service-accounts-link"
            navigate={~p"/dashboard/accounts/#{@current_account.slug}/service-accounts"}
          >service account</.text_link><span :if={!@can_view_services?}>service account</span>
          instead. For a client that only takes a fixed header, use an API key.
        </p>
      </.panel>

      <.panel id="mcp-setup" title="Set up a client" icon="hero-wrench-screwdriver">
        <.tabs id="mcp-clients" label="Client">
          <:tab id="hosted" label="Hosted agents">
            <p class="text-sm">
              Add a custom connector (a remote MCP server), paste the server URL and sign in
              to approve access. If registration fails, ask your administrator to check that
              the agent's OAuth callback URL is allowed.
            </p>
          </:tab>
          <:tab id="cursor" label="Cursor">
            <.code_block title=".cursor/mcp.json">
              <:source>{@snippets.cursor}</:source>
            </.code_block>
          </:tab>
          <:tab id="vscode" label="VS Code">
            <.code_block title=".vscode/mcp.json">
              <:source>{@snippets.vscode}</:source>
            </.code_block>
          </:tab>
          <:tab id="amp" label="Amp">
            <.code_block title="Amp settings">
              <:source>{@snippets.amp}</:source>
            </.code_block>
          </:tab>
          <:tab id="api-key" label="API key">
            <p class="mb-3 text-sm">
              For clients that send their own headers. Use a service account API key with
              <.tag>mcp:read</.tag>
              or <.tag>mcp:write</.tag>. It acts as the service account, with its permissions
              instead of yours.
            </p>
            <.code_block title="mcp.json">
              <:source>{@snippets.api_key}</:source>
            </.code_block>
          </:tab>
        </.tabs>
      </.panel>

      <section id="mcp-tools-section" class="space-y-3">
        <.header>
          Tools
          <:subtitle>
            What an agent can call here. A tool needs its access on the connection and its
            permission in your roles.
          </:subtitle>
        </.header>
        <.table id="mcp-tools" rows={@tools} row_id={&"mcp-tool-#{&1.name}"} empty={@tools == []}>
          <:empty_state>
            <.empty_state id="mcp-tools-empty" icon="hero-cpu-chip" title="No tools">
              This server has no tools yet.
            </.empty_state>
          </:empty_state>
          <:col :let={tool} label="Tool">
            <.tag>{tool.name}</.tag>
            <p :if={tool.description} class="mt-1 text-sm text-muted">{tool.description}</p>
          </:col>
          <:col :let={tool} label="Access">{kind_label(tool.scope)}</:col>
          <:col :let={tool} label="Permission">
            <.tag :if={tool.permission}>{tool.permission}</.tag>
            <span :if={!tool.permission} class="text-muted">Any member</span>
          </:col>
          <:col :let={tool} label="You">
            <.status_badge
              id={"mcp-tool-allowed-#{tool.name}"}
              kind={if tool.allowed?, do: "primary", else: "neutral"}
            >
              {if tool.allowed?, do: "Allowed", else: "Not allowed"}
            </.status_badge>
          </:col>
        </.table>
      </section>

      <section id="mcp-grants-section" class="space-y-3">
        <.header>
          Connected apps
          <:subtitle>
            Apps you allowed to use this account. Revoking one ends its access at once.
          </:subtitle>
        </.header>
        <.table
          id="mcp-grants"
          rows={@grants}
          row_id={&"mcp-grant-#{&1.client_id}"}
          empty={@grants == []}
        >
          <:empty_state>
            <.empty_state id="mcp-grants-empty" icon="hero-link" title="No connected apps">
              Apps you connect with OAuth show up here.
            </.empty_state>
          </:empty_state>
          <:col :let={grant} label="App"><span class="font-medium">{grant.client_name}</span></:col>
          <:col :let={grant} label="Access">{access_label(grant.scopes)}</:col>
          <:col :let={grant} label="Connected">
            <span class="font-mono text-xs">{Format.timestamp(grant.connected_at)}</span>
          </:col>
          <:action :let={grant}>
            <.button
              id={"revoke-grant-#{grant.client_id}"}
              type="button"
              variant="ghost"
              size="sm"
              icon="hero-no-symbol-mini"
              phx-click="ask_revoke"
              phx-value-id={grant.client_id}
              aria-label={"Revoke #{grant.client_name}"}
            >
              Revoke
            </.button>
          </:action>
        </.table>
      </section>
    </div>

    <.confirm_dialog
      :if={@revoke_grant}
      id="revoke-grant"
      title="Revoke access"
      confirm_label="Revoke access"
      on_confirm={JS.push("revoke", value: %{id: @revoke_grant.client_id})}
      on_cancel="cancel_revoke"
    >
      <strong>{@revoke_grant.client_name}</strong>
      can no longer use {@current_account.name} until you connect it again.
    </.confirm_dialog>
    """
  end
end
