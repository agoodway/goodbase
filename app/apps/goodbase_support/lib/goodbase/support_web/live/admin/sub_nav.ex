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
      class="tabs tabs-border border-b border-base-300"
    >
      <.link
        id="admin-support-nav-tickets"
        navigate="/admin/support"
        aria-current={@current == :tickets && "page"}
        class={[
          "tab gap-1.5 font-mono text-xs",
          if(@current == :tickets,
            do: "tab-active font-medium text-primary",
            else: "text-muted hover:text-base-content"
          )
        ]}
      >
        <.icon name="hero-ticket-mini" class="size-4" /> Tickets
      </.link>
      <.link
        id="admin-support-nav-chats"
        navigate="/admin/support/chats"
        aria-current={@current == :chats && "page"}
        class={[
          "tab gap-1.5 font-mono text-xs",
          if(@current == :chats,
            do: "tab-active font-medium text-primary",
            else: "text-muted hover:text-base-content"
          )
        ]}
      >
        <.icon name="hero-chat-bubble-left-right-mini" class="size-4" /> Live chats
      </.link>
    </nav>
    """
  end
end
