defmodule GoodBase.PaymentsWeb.CheckoutReturnController do
  @moduledoc """
  Handles the post-Checkout return redirect at
  `/dashboard/accounts/:account_slug/billing/return`.

  Verifies `billing:manage`, fetches and mirrors the completed Checkout Session
  immediately so the billing page reflects the new subscription even if the
  Stripe webhook has not yet arrived, and redirects to the billing page.
  """
  use GoodBase.PaymentsWeb, :controller

  alias GoodBase.Authorization
  alias GoodBase.Payments.Checkout

  @doc "Syncs the completed Checkout Session (if `session_id` is present) and redirects to billing."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, params) do
    scope = conn.assigns.current_scope
    slug = conn.assigns.current_account.slug
    billing_path = "/dashboard/accounts/#{slug}/billing"

    cond do
      not Authorization.can?(scope, "billing:manage") ->
        conn
        |> put_flash(:error, "You do not have permission to manage billing for this account.")
        |> redirect(to: "/dashboard/accounts/#{slug}")

      is_binary(params["session_id"]) and params["session_id"] != "" ->
        case Checkout.complete_return(scope, params["session_id"]) do
          {:ok, _synced} ->
            conn
            |> put_flash(:info, "Your subscription has been updated.")
            |> redirect(to: billing_path)

          {:error, :unauthorized} ->
            conn
            |> put_flash(:error, "Unable to verify that checkout session for this account.")
            |> redirect(to: billing_path)

          {:error, _reason} ->
            conn
            |> put_flash(
              :info,
              "Checkout completed. Billing status will update as soon as confirmation arrives."
            )
            |> redirect(to: billing_path)
        end

      true ->
        redirect(conn, to: billing_path)
    end
  end
end
