defmodule GoodBaseWeb.NotificationBell do
  @moduledoc """
  The notification bell in the dashboard header: an unread count badge and a
  panel with the 10 newest notifications, \"Mark read\", \"Mark all read\"
  and a link to the inbox.

  The panel's list loads when it opens. `GoodBaseWeb.NotificationHook` keeps
  the badge live through the shared dashboard count and revision. Every action goes through `GoodBase.Notifications`,
  which only touches the viewer's own notifications.
  """
  use GoodBaseWeb, :live_component

  import GoodBaseWeb.Components.Notifications

  alias GoodBase.Notifications

  @panel_size 10

  @impl true
  def mount(socket), do: {:ok, assign(socket, items: [], loaded?: false)}

  @impl true
  def update(%{revision: revision} = assigns, socket) do
    refresh? = socket.assigns.loaded? and socket.assigns[:revision] != revision
    socket = assign(socket, assigns)
    {:ok, if(refresh?, do: load_items(socket), else: socket)}
  end

  def update(assigns, socket) do
    {:ok,
     socket |> assign(id: assigns.id, current_scope: assigns.current_scope) |> assign_count()}
  end

  @impl true
  def handle_event("load", _params, socket), do: {:noreply, load_items(socket)}

  def handle_event("mark_read", %{"id" => id}, socket) when is_binary(id) do
    _ = Notifications.mark_read(socket.assigns.current_scope, %{ids: [id]})
    {:noreply, socket |> assign_count() |> load_items()}
  end

  def handle_event("mark_all_read", _params, socket) do
    {:ok, _} = Notifications.mark_read(socket.assigns.current_scope, %{all: true})
    {:noreply, socket |> assign_count() |> load_items()}
  end

  defp assign_count(socket),
    do: assign(socket, :count, Notifications.unread_count(socket.assigns.current_scope))

  defp load_items(socket) do
    {:ok, items} =
      Notifications.list_notifications(socket.assigns.current_scope, limit: @panel_size)

    assign(socket, items: items, loaded?: true)
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        account: assigns.current_scope.account,
        count_text: if(assigns.count > 99, do: "99+", else: to_string(assigns.count)),
        label:
          if(assigns.count == 0,
            do: "Notifications",
            else: "Notifications, #{assigns.count} unread"
          )
      )

    ~H"""
    <div id={@id} class="relative flex">
      <.popover
        id="notification-bell-panel"
        side="bottom"
        align="end"
        arrow={false}
        class={[
          "w-80 max-w-[calc(100vw-1rem)] p-0",
          "[&_.popover-heading]:mb-0 [&_.popover-heading]:border-b [&_.popover-heading]:border-base-300/60 [&_.popover-heading]:px-3 [&_.popover-heading]:py-2"
        ]}
        on_open="load"
        target={"##{@id}"}
        restore_focus
      >
        <:trigger variant="ghost" size="sm" aria-label={@label} class="relative px-1.5">
          <.icon name="hero-bell" class="size-4" />
          <span
            :if={@count > 0}
            id="notification-bell-count"
            aria-hidden="true"
            class="absolute -right-1 -top-1 min-w-4 rounded-full bg-primary px-1 font-mono text-[10px] font-semibold leading-4 text-primary-content"
          >
            {@count_text}
          </span>
        </:trigger>
        <:title>Notifications</:title>
        <ul
          :if={@items != []}
          id="notification-bell-items"
          class="max-h-96 divide-y divide-base-300/60 overflow-y-auto"
        >
          <.notification_item
            :for={item <- @items}
            id={"notification-bell-item-#{item.notification.id}"}
            item={item}
            account={@account}
            target={@myself}
            compact
          />
        </ul>
        <p
          :if={@loaded? && @items == []}
          id="notification-bell-empty"
          class="px-3 py-4 text-sm text-muted"
        >
          No notifications yet.
        </p>
        <div class="flex items-center justify-between gap-2 border-t border-base-300/60 px-3 py-2">
          <.button
            id="notification-bell-mark-all"
            type="button"
            variant="ghost"
            size="sm"
            phx-click="mark_all_read"
            phx-target={@myself}
            disabled={@count == 0}
          >
            Mark all read
          </.button>
          <.button
            id="notification-bell-view-all"
            navigate={~p"/dashboard/accounts/#{@account.slug}/notifications"}
            variant="ghost"
            size="sm"
          >
            View all
          </.button>
        </div>
      </.popover>
    </div>
    """
  end
end
