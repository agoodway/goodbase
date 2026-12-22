defmodule GoodBase.PaymentsWeb.CheckoutReturnController do
  @moduledoc """
  Handles the post-Checkout return redirect at
  `/dashboard/accounts/:account_slug/billing/return`.
  """
  use GoodBase.PaymentsWeb, :controller

  @doc "Redirects back to the account billing page after Stripe Checkout completes."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, _params) do
    slug = conn.assigns.current_account.slug
    redirect(conn, to: "/dashboard/accounts/#{slug}/billing")
  end
end
