defmodule GoodBaseWeb.NotificationsLive do
  @moduledoc """
  The viewer's notifications in the current account, newest first.

  Filters are a LiveFilter bar kept in the URL (`status=eq.unread`,
  `kind=eq.<kind name>`). New notifications arrive live through
  `GoodBaseWeb.NotificationHook`.

  `:open` (`/notifications/:id/open`) is where an item links: it marks the
  notification read on the server, then follows its path, so a live
  navigation cannot drop the mark. An id outside the viewer's inbox, or one
  with no path, lands on the inbox.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.Components.Notifications

  alias GoodBase.Notifications
  alias GoodBase.Notifications.Catalog

  @page_size 50

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Notifications",
       active_nav: :notifications,
       breadcrumbs: [%{label: "Notifications"}],
       list_options: [],
       cursor: nil,
       empty?: true
     )
     |> stream_configure(:notifications, dom_id: &"notification-#{&1.notification.id}")
     |> stream(:notifications, [])}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, %{assigns: %{live_action: :open}} = socket) do
    scope = socket.assigns.current_scope

    case Notifications.fetch_notification(scope, id) do
      {:ok, %{notification: notification, rendered: %{path: "/" <> _ = path}}} ->
        _ = Notifications.mark_read(scope, %{ids: [notification.id]})

        if String.starts_with?(path, "//"),
          do: {:noreply, push_navigate(socket, to: inbox_path(socket))},
          else: {:noreply, redirect(socket, to: path)}

      _ ->
        {:noreply, push_navigate(socket, to: inbox_path(socket))}
    end
  end

  def handle_params(params, _uri, socket) do
    config = filter_config()
    {parsed, _other} = params |> string_params() |> LiveFilter.from_params(config)
    filters = offered_filters(parsed)

    {:noreply,
     socket
     |> LiveFilter.init(config, filters)
     |> assign(list_options: list_options(filters))
     |> load_page(nil)}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: inbox_path(socket, params))}
  end

  @doc false
  # Called by `GoodBaseWeb.NotificationHook`.
  @spec handle_notification(term(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def handle_notification({:notification, id}, %{assigns: %{live_action: :index}} = socket) do
    with {:ok, item} <- Notifications.fetch_notification(socket.assigns.current_scope, id),
         true <- matches?(item, socket.assigns.list_options) do
      socket |> assign(empty?: false) |> stream_insert(:notifications, item, at: 0)
    else
      _ -> socket
    end
  end

  def handle_notification(
        {:notifications_marked, _selection},
        %{assigns: %{live_action: :index}} = socket
      ),
      do: load_page(socket, nil)

  def handle_notification(_message, socket), do: socket

  defp matches?(item, options) do
    options[:kind] in [nil, item.kind.name] and
      (options[:unread] != true or is_nil(item.notification.read_at))
  end

  @impl true
  def handle_event("load-more", _params, socket),
    do: {:noreply, load_page(socket, socket.assigns.cursor)}

  def handle_event("mark_read", %{"id" => id}, socket) when is_binary(id) do
    _ = Notifications.mark_read(socket.assigns.current_scope, %{ids: [id]})
    {:noreply, socket}
  end

  def handle_event("mark_all_read", _params, socket) do
    {:ok, _} = Notifications.mark_read(socket.assigns.current_scope, %{all: true})
    {:noreply, socket}
  end

  # Loads one page into the stream: the first when `cursor` is nil (replacing
  # what is shown), otherwise the page after `cursor` (appended).
  defp load_page(socket, cursor) do
    opts = socket.assigns.list_options ++ [limit: @page_size, after: cursor]

    items =
      case Notifications.list_notifications(socket.assigns.current_scope, opts) do
        {:ok, items} -> items
        {:error, _} -> []
      end

    next_cursor =
      case List.last(items) do
        last when length(items) == @page_size -> last.notification.id
        _short_page -> nil
      end

    socket
    |> assign(cursor: next_cursor)
    |> assign(empty?: if(cursor, do: socket.assigns.empty?, else: items == []))
    |> stream(:notifications, items, reset: is_nil(cursor))
  end

  defp inbox_path(socket, params \\ %{}),
    do: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}/notifications?#{params}"

  ## Filters

  defp filter_config do
    [
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        options: [{"Unread", "unread"}],
        always_on: true
      ),
      LiveFilter.select(:kind,
        label: "Kind",
        operators: [:eq],
        options: Enum.map(Catalog.all(), &{&1.label, &1.name}),
        always_on: true
      )
    ]
  end

  # LiveFilter reads string values only; `?kind[]=a` is not a filter.
  defp string_params(params), do: Map.filter(params, fn {_key, value} -> is_binary(value) end)

  defp offered_filters(filters) do
    Enum.flat_map(filters, fn filter ->
      cond do
        filter.operator in filter.config.operators -> [filter]
        filter.config.always_on -> [LiveFilter.Filter.new(filter.config)]
        true -> []
      end
    end)
  end

  defp list_options(filters) do
    for filter <- filters, {:ok, option} <- [list_option(filter)], do: option
  end

  defp list_option(%{field: :status, operator: :eq, value: "unread"}), do: {:ok, {:unread, true}}

  defp list_option(%{field: :kind, operator: :eq, value: kind}) do
    if Catalog.kind?(kind), do: {:ok, {:kind, kind}}, else: :error
  end

  defp list_option(_filter), do: :error

  ## Rendering

  @impl true
  def render(assigns) do
    ~H"""
    <div id="notifications-page" class="space-y-6">
      <.header icon="hero-bell">
        Notifications
        <:subtitle>What happened in this account that concerns you.</:subtitle>
        <:actions>
          <.button
            id="notifications-mark-all"
            type="button"
            size="sm"
            phx-click="mark_all_read"
          >
            Mark all read
          </.button>
          <.button
            id="notifications-settings-link"
            navigate={~p"/dashboard/accounts/#{@current_account.slug}/settings/notifications"}
            variant="ghost"
            size="sm"
            icon="hero-cog-6-tooth-mini"
          >
            Settings
          </.button>
        </:actions>
      </.header>

      <div id="notifications-filters" class="flex flex-wrap items-center gap-2">
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>

      <.panel :if={!@empty?}>
        <ul
          id="notifications"
          phx-update="stream"
          class="-mx-4 -my-3 divide-y divide-base-300/60"
        >
          <.notification_item
            :for={{dom_id, item} <- @streams.notifications}
            id={dom_id}
            item={item}
            account={@current_account}
          />
        </ul>
      </.panel>

      <.empty_state
        :if={@empty?}
        id="notifications-empty"
        icon="hero-bell"
        title={if @list_options == [], do: "No notifications yet", else: "No notifications match"}
      >
        {if @list_options == [],
          do: "You'll see what happens in this account here.",
          else: "Change or clear the filters to see more."}
      </.empty_state>

      <div :if={@cursor} class="flex justify-center">
        <.button id="load-more" variant="outline" phx-click="load-more" phx-disable-with="Loading...">
          Load more
        </.button>
      </div>
    </div>
    """
  end
end
