defmodule GoodBase.SearchExample.ScopeHostLive do
  @moduledoc false
  use Phoenix.LiveView

  import GoodBase.SearchWeb.Components

  @impl true
  def mount(_params, %{"scopes" => scopes}, socket),
    do: {:ok, assign(socket, scopes: scopes, scope: hd(scopes), value: ["7"])}

  @impl true
  def handle_event("switch", _params, socket),
    do: {:noreply, assign(socket, scope: List.last(socket.assigns.scopes))}

  @impl true
  def render(assigns) do
    ~H"""
    <form id="host-form">
      <.autocomplete
        id="host-cities"
        name="cities"
        value={@value}
        label="Cities"
        resource={GoodBase.SearchExample.Cities}
        scope={@scope}
        multiple
      />
    </form>
    """
  end
end
