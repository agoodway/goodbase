defmodule GoodBase.SupportWeb.Admin.SubNav do
  @moduledoc """
  Feature-local sub-navigation switching between Tickets and Live chats inside
  `/admin/support`.
  """
  use GoodBase.SupportWeb, :html

  @doc "Renders the Tickets / Live chats sub-navigation bar."
  attr :current, :atom, required: true, values: [:tickets, :chats]

  @spec bar(map()) :: Phoenix.LiveView.Rendered.t()
  def bar(assigns) do
    ~H"""
    <nav
      id="admin-support-subnav"
      aria-label="Support sections"
      class="flex items-center gap-2 border-b border-base-300 pb-2"
    >
      <.link
        id="admin-support-nav-tickets"
        navigate="/admin/support"
        aria-current={@current == :tickets && "page"}
        class={["nav-item py-1.5", @current == :tickets && "active"]}
      >
        <.icon name="hero-ticket-mini" class="size-4" /> Tickets
      </.link>
      <.link
        id="admin-support-nav-chats"
        navigate="/admin/support/chats"
        aria-current={@current == :chats && "page"}
        class={["nav-item py-1.5", @current == :chats && "active"]}
      >
        <.icon name="hero-chat-bubble-left-right-mini" class="size-4" /> Live chats
      </.link>
    </nav>
    """
  end
end
