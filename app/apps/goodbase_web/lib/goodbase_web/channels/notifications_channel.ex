defmodule GoodBaseWeb.NotificationsChannel do
  @moduledoc """
  Per-account real-time notification feed on `GoodBaseWeb.ApiSocket`.

  Topic: `"notifications:<account_slug>"`.

  Reuses `GoodBase.Notifications.subscribe/1` (the same PubSub topic that drives
  LiveView's `NotificationHook`) and pushes `"notification"` and
  `"notifications_marked"` events to connected SPA clients.
  """
  use GoodBaseWeb, :channel

  alias GoodBase.{AccountContext, Authorization, Notifications}
  alias GoodBase.Accounts.Account

  @impl true
  def join("notifications:" <> slug, _params, socket) do
    with {:scope, true} <- {:scope, "api:read" in (socket.assigns[:scopes] || [])},
         true <- Account.valid_slug?(slug),
         {:ok, %Account{} = account} <- AccountContext.get_active_account_by_slug(slug),
         :ok <- Authorization.subscribe(account.id),
         {:ok, account_scope} <- GoodBaseWeb.ApiSocket.authorize_account(socket, account.id, nil) do
      :ok = Notifications.subscribe(account_scope)
      unread_count = Notifications.unread_count(account_scope)

      {:ok, %{unread_count: unread_count},
       socket
       |> assign(:account_scope, account_scope)
       |> assign(:account_id, account.id)}
    else
      {:error, :unavailable} -> {:error, %{reason: "unavailable"}}
      {:scope, false} -> {:error, %{reason: "insufficient_scope"}}
      _ -> {:error, %{reason: "not_found"}}
    end
  end

  @impl true
  def handle_info({:permissions_changed, account_id}, socket) do
    if socket.assigns[:account_id] == account_id do
      recheck_access(socket, account_id)
    else
      {:noreply, socket}
    end
  end

  def handle_info({kind, value}, socket) when kind in [:notification, :notifications_marked] do
    with {:noreply, fresh} <- recheck_access(socket, socket.assigns.account_id) do
      count = Notifications.unread_count(fresh.assigns.account_scope)

      case kind do
        :notification ->
          push(fresh, "notification", %{id: value, unread_count: count})

        :notifications_marked ->
          push(fresh, "notifications_marked", %{
            selection: serialize_selection(value),
            unread_count: count
          })
      end

      {:noreply, fresh}
    end
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  defp recheck_access(socket, id) do
    case GoodBaseWeb.ApiSocket.authorize_account(socket, id, nil) do
      {:ok, scope} -> {:noreply, assign(socket, :account_scope, scope)}
      _ -> {:stop, :normal, socket}
    end
  end

  defp serialize_selection(%{all: true}), do: %{all: true}
  defp serialize_selection(%{ids: ids}) when is_list(ids), do: %{ids: ids}
  defp serialize_selection(_), do: %{}
end
