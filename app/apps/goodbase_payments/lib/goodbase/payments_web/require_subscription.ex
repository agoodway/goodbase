defmodule GoodBase.PaymentsWeb.RequireSubscription do
  @moduledoc """
  LiveView `on_mount` hook and Plug paywall backed by
  `GoodBase.Payments.Entitlements`.

  ## LiveView usage

      on_mount {GoodBase.PaymentsWeb.RequireSubscription, :active}
      on_mount {GoodBase.PaymentsWeb.RequireSubscription, plans: ["team", "scale"]}

  ## Plug usage

      plug GoodBase.PaymentsWeb.RequireSubscription, requirement: :active
      plug GoodBase.PaymentsWeb.RequireSubscription, requirement: [plans: ["team", "scale"]]

  Unentitled accounts are redirected to `/dashboard/accounts/:account_slug/billing`
  with an error flash.
  """

  @behaviour Plug

  import Phoenix.Controller, only: [put_flash: 3, redirect: 2]
  import Plug.Conn, only: [halt: 1]

  alias GoodBase.Payments.Entitlements
  alias Phoenix.LiveView

  @default_message "An active subscription is required to access this feature."

  @doc "LiveView `on_mount` callback checking `GoodBase.Payments.Entitlements.entitled?/2`."
  @spec on_mount(
          :active | {:plan, String.t() | atom()} | keyword(),
          map(),
          map(),
          LiveView.Socket.t()
        ) :: {:cont, LiveView.Socket.t()} | {:halt, LiveView.Socket.t()}
  def on_mount(requirement, _params, _session, socket) do
    case socket.assigns[:current_account] do
      %{id: account_id, slug: slug} when is_binary(account_id) and is_binary(slug) ->
        if Entitlements.entitled?(account_id, requirement) do
          {:cont, socket}
        else
          socket =
            socket
            |> LiveView.put_flash(:error, @default_message)
            |> LiveView.redirect(to: "/dashboard/accounts/#{slug}/billing")

          {:halt, socket}
        end

      _ ->
        {:cont, socket}
    end
  end

  @impl Plug
  @doc "Initializes plug options (`:requirement` defaults to `:active`, `:message` optional)."
  @spec init(keyword()) :: keyword()
  def init(opts) do
    [
      requirement: Keyword.get(opts, :requirement, :active),
      message: Keyword.get(opts, :message, @default_message)
    ]
  end

  @impl Plug
  @doc "Redirects unentitled account requests to the account billing page."
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(conn, opts) do
    case conn.assigns[:current_account] do
      %{id: account_id, slug: slug} when is_binary(account_id) and is_binary(slug) ->
        if Entitlements.entitled?(account_id, Keyword.fetch!(opts, :requirement)) do
          conn
        else
          conn
          |> put_flash(:error, Keyword.fetch!(opts, :message))
          |> redirect(to: "/dashboard/accounts/#{slug}/billing")
          |> halt()
        end

      _ ->
        conn
    end
  end
end
