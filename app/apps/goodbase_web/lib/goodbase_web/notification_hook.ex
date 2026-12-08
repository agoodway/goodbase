defmodule GoodBaseWeb.NotificationHook do
  @moduledoc """
  Keeps every connected account page's notification bell
  (`GoodBaseWeb.NotificationBell`) live. Attached by
  `GoodBaseWeb.UserAuth`'s `:load_account_context`.

  On a connected mount it subscribes the page to the viewer's notifications
  in the account (`GoodBase.Notifications.subscribe/1`) and attaches a
  halting `:handle_info` hook, so these messages never reach a LiveView's
  `handle_info/2`:

    * `{:notification, id}`: a notification arrived (only its id is sent);
    * `{:notifications_marked, selection}`: some were marked read, here or
      in another tab.

  Each updates the bell. A LiveView may also react by defining

      @spec handle_notification(message :: term(), Phoenix.LiveView.Socket.t()) ::
              Phoenix.LiveView.Socket.t()
      def handle_notification(message, socket)

  as the inbox page (`GoodBaseWeb.NotificationsLive`) does.
  """

  alias GoodBase.Accounts.Scope
  alias GoodBase.Notifications

  @bell_id "notification-bell"

  @doc "Subscribes a connected page to `scope`'s notifications and attaches the hook."
  @spec attach(Phoenix.LiveView.Socket.t(), Scope.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket, %Scope{} = scope) do
    if Phoenix.LiveView.connected?(socket) do
      :ok = Notifications.subscribe(scope)
      Phoenix.LiveView.attach_hook(socket, :notifications, :handle_info, &handle_info/2)
    else
      socket
    end
  end

  defp handle_info({tag, _} = message, socket)
       when tag in [:notification, :notifications_marked] do
    Phoenix.LiveView.send_update(GoodBaseWeb.NotificationBell, id: @bell_id, event: :changed)

    view = socket.view
    Code.ensure_loaded(view)

    socket =
      if function_exported?(view, :handle_notification, 2),
        do: view.handle_notification(message, socket),
        else: socket

    {:halt, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}
end
