defmodule GoodBaseWeb.WebMCPLive do
  @moduledoc false
  use Phoenix.LiveView
  alias GoodBaseWeb.WebMCP.Live
  on_mount {GoodBaseWeb.UserAuth, :require_authenticated}

  @impl true
  def mount(_, session, socket) do
    {:ok, scope} =
      GoodBase.Authorization.load_scope(socket.assigns.current_scope, session["account"])

    scope = if session["impersonating"], do: %{scope | impersonator: %{}}, else: scope

    socket =
      socket
      |> assign(:current_scope, scope)
      |> Live.attach(session["allowed"], writes: session["writes"])

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="demo"><Live.review pending={@webmcp_review} /></div>
    """
  end

  @impl true
  def handle_event("ping", _, socket), do: {:reply, %{"pong" => true}, socket}
end
