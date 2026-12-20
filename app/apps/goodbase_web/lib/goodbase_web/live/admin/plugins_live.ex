defmodule GoodBaseWeb.Admin.PluginsLive do
  @moduledoc "Read-only deployment inventory for superadmins."
  use GoodBaseWeb, :live_view

  @impl true
  def mount(_, _, socket), do: {:ok, socket |> assign(page_title: "Plugins") |> load()}

  @impl true
  def handle_event("refresh", _, socket), do: {:noreply, load(socket)}

  defp load(socket) do
    case GoodBaseWeb.PluginHost.inventory(socket.assigns.current_scope) do
      {:ok, entries} -> assign(socket, entries: entries)
      _ -> assign(socket, entries: nil)
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Plugins" active={:plugins}>
      <div id="plugin-inventory" class="min-w-0 space-y-6 [overflow-wrap:anywhere]">
        <.header>
          Installed plugins
          <:actions><.button id="refresh-inventory" phx-click="refresh">Refresh</.button></:actions>
        </.header>
        <.empty_state :if={is_nil(@entries)}>
          Inventory unavailable. Check deployment readiness and refresh.
        </.empty_state>
        <.empty_state :if={@entries == []}>
          No plugins installed. Add a package to the deployment to get started.
        </.empty_state>
        <.table :if={@entries not in [nil, []]} id="release-plugins" rows={@entries}>
          <:col :let={p} label="Plugin">{p.id}</:col>
          <:col :let={p} label="Version">{p.version}</:col>
          <:col :let={p} label="Readiness">
            <.status_badge>{p.readiness}</.status_badge>
          </:col>
          <:col :let={p} label="Activation">{p.activation}</:col>
          <:col :let={p} label="Status">{p.assignments}</:col>
          <:col :let={p} label="Unavailable integrations">{Enum.join(p.unavailable, ", ")}</:col>
        </.table>
      </div>
    </Layouts.admin>
    """
  end
end
