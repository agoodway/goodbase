defmodule GoodBaseWeb.NotificationUnsubscribeController do
  @moduledoc """
  The one-click unsubscribe link in notification emails. It needs no login:
  the signed token in the path names the user, account and kind.

  GET only shows a confirm button, because mail scanners follow links. POST,
  from that button or from a mail client's `List-Unsubscribe-Post`, turns
  the kind's email off. A bad, expired or stale link changes nothing.
  """
  use GoodBaseWeb, :controller

  alias GoodBase.Notifications
  alias GoodBaseWeb.NotificationLinks

  @doc "Shows the unsubscribe confirmation."
  def show(conn, %{"token" => token}) do
    with {:ok, {user_id, account_id, kind}} <- NotificationLinks.verify(token),
         {:ok, target} <- Notifications.unsubscribe_target(user_id, account_id, kind) do
      render(conn, :show,
        state: :confirm,
        token: token,
        kind: target.kind,
        account: target.account
      )
    else
      _ -> expired(conn)
    end
  end

  @doc "Turns the kind's email off."
  def create(conn, %{"token" => token}) do
    with {:ok, {user_id, account_id, kind}} <- NotificationLinks.verify(token),
         {:ok, target} <- Notifications.unsubscribe(user_id, account_id, kind) do
      render(conn, :show,
        state: :done,
        kind: target.kind,
        account: target.account,
        settings_url: NotificationLinks.settings_url(target.account)
      )
    else
      _ -> expired(conn)
    end
  end

  defp expired(conn) do
    conn
    |> put_status(:bad_request)
    |> render(:show, state: :expired)
  end
end
