defmodule GoodBaseWeb.NotificationUnsubscribeController do
  @moduledoc """
  The one-click unsubscribe link in notification emails. It needs no login:
  the signed token in the path names the user, the account, and one kind or
  the digest.

  GET only shows a confirm button, because mail scanners follow links. POST,
  from that button or from a mail client's `List-Unsubscribe-Post`, turns
  the kind's email off, or the digest. A bad, expired or stale link changes
  nothing.
  """
  use GoodBaseWeb, :controller

  alias GoodBase.Notifications
  alias GoodBaseWeb.NotificationLinks

  plug :assign_page_title

  defp assign_page_title(conn, _opts), do: assign(conn, :page_title, "Unsubscribe")

  @doc "Shows the unsubscribe confirmation."
  def show(conn, %{"token" => token}) do
    case target(token, :show) do
      {:ok, target} -> render(conn, :show, Map.merge(target, %{state: :confirm, token: token}))
      _ -> expired(conn)
    end
  end

  @doc "Turns the kind's email, or the digest, off."
  def create(conn, %{"token" => token}) do
    case target(token, :create) do
      {:ok, target} ->
        render(
          conn,
          :show,
          Map.merge(target, %{
            state: :done,
            settings_url: NotificationLinks.settings_url(target.account)
          })
        )

      _ ->
        expired(conn)
    end
  end

  # `kind: nil` means the digest.
  defp target(token, action) do
    case NotificationLinks.verify(token) do
      {:ok, {:kind, user_id, account_id, kind}} ->
        result =
          if action == :create,
            do: Notifications.unsubscribe(user_id, account_id, kind),
            else: Notifications.unsubscribe_target(user_id, account_id, kind)

        with {:ok, target} <- result, do: {:ok, %{kind: target.kind, account: target.account}}

      {:ok, {:digest, user_id, account_id}} ->
        result =
          if action == :create,
            do: Notifications.disable_digest(user_id, account_id),
            else: Notifications.digest_unsubscribe_target(user_id, account_id)

        with {:ok, account} <- result, do: {:ok, %{kind: nil, account: account}}

      :error ->
        :error
    end
  end

  defp expired(conn) do
    conn
    |> put_status(:bad_request)
    |> render(:show, state: :expired)
  end
end
