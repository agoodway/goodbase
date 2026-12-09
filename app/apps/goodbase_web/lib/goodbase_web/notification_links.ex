defmodule GoodBaseWeb.NotificationLinks do
  @moduledoc """
  The absolute links in notification emails (`GoodBase.Notifications.Links`),
  built on `GoodBaseWeb.Endpoint`'s URL, and the signed unsubscribe token.

  An unsubscribe token binds one user and account, and either one kind or
  the digest, so it cannot be used for anyone or anything else. It is valid
  for a year.
  """
  use GoodBaseWeb, :verified_routes

  @behaviour GoodBase.Notifications.Links

  @salt "notification unsubscribe"
  @max_age 365 * 86_400

  @impl true
  def absolute_url(path), do: GoodBaseWeb.Endpoint.url() <> path

  @impl true
  def settings_url(account),
    do: absolute_url(~p"/dashboard/accounts/#{account.slug}/settings/notifications")

  @impl true
  def unsubscribe_url(user_id, account_id, kind),
    do: absolute_url(~p"/notifications/unsubscribe/#{sign(user_id, account_id, kind)}")

  @impl true
  def digest_unsubscribe_url(user_id, account_id),
    do: absolute_url(~p"/notifications/unsubscribe/#{sign_digest(user_id, account_id)}")

  @doc "Signs an unsubscribe token for one user's digest in one account."
  @spec sign_digest(String.t(), String.t()) :: String.t()
  def sign_digest(user_id, account_id),
    do:
      Phoenix.Token.sign(GoodBaseWeb.Endpoint, @salt, %{
        "u" => user_id,
        "a" => account_id,
        "d" => true
      })

  @doc "Signs an unsubscribe token for one user, account and kind."
  @spec sign(String.t(), String.t(), String.t()) :: String.t()
  def sign(user_id, account_id, kind) do
    Phoenix.Token.sign(GoodBaseWeb.Endpoint, @salt, %{
      "u" => user_id,
      "a" => account_id,
      "k" => kind
    })
  end

  @doc """
  Verifies an unsubscribe token. Returns `{:ok, {:kind, user_id, account_id,
  kind}}`, `{:ok, {:digest, user_id, account_id}}` or `:error`.
  """
  @spec verify(String.t()) ::
          {:ok, {:kind, String.t(), String.t(), String.t()} | {:digest, String.t(), String.t()}}
          | :error
  def verify(token) do
    case Phoenix.Token.verify(GoodBaseWeb.Endpoint, @salt, token, max_age: @max_age) do
      {:ok, %{"u" => u, "a" => a, "k" => k} = payload}
      when is_binary(u) and is_binary(a) and is_binary(k) and not is_map_key(payload, "d") ->
        {:ok, {:kind, u, a, k}}

      {:ok, %{"u" => u, "a" => a, "d" => true} = payload}
      when is_binary(u) and is_binary(a) and not is_map_key(payload, "k") ->
        {:ok, {:digest, u, a}}

      _ ->
        :error
    end
  end
end
