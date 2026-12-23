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
  alias GoodBase.Payments.{Checkout, Order, Subscription}

  require Logger

  @doc "Syncs the completed Checkout Session (if `session_id` is present) and redirects to billing."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, params) do
    scope = conn.assigns.current_scope
    account = conn.assigns.current_account
    slug = account.slug
    billing_path = "/dashboard/accounts/#{slug}/billing"

    cond do
      not Authorization.can?(scope, "billing:manage") ->
        conn
        |> put_flash(:error, "You do not have permission to manage billing for this account.")
        |> redirect(to: "/dashboard/accounts/#{slug}")

      is_binary(params["session_id"]) and params["session_id"] != "" ->
        session_id = params["session_id"]

        case Checkout.complete_return(scope, session_id) do
          {:ok, synced} ->
            {level, message} = flash_for_synced(synced)

            conn
            |> put_flash(level, message)
            |> redirect(to: billing_path)

          {:error, :unauthorized} ->
            conn
            |> put_flash(:error, "Unable to verify that checkout session for this account.")
            |> redirect(to: billing_path)

          {:error, :permanent, reason} ->
            Logger.error(
              "Checkout return permanent sync failure account_id=#{account.id} " <>
                "session_id=#{session_id} reason=#{inspect(reason)}"
            )

            conn
            |> put_flash(
              :error,
              "We received your payment, but billing could not be activated automatically. Please contact support."
            )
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

  defp flash_for_synced(%{subscription: %Subscription{}}),
    do: {:info, "Your subscription has been updated."}

  defp flash_for_synced(%{order: %Order{status: :paid, credits_granted: credits}})
       when credits > 0,
       do: {:info, "Payment confirmed. #{credits} credits have been added to your account."}

  defp flash_for_synced(%{order: %Order{status: :paid}}),
    do: {:info, "Payment confirmed. Your purchase is complete."}

  defp flash_for_synced(%{order: %Order{status: :pending}}),
    do: {:info, "Checkout submitted. Your payment is pending confirmation."}

  defp flash_for_synced(%{order: %Order{status: :failed}}),
    do: {:error, "Your payment could not be completed. Please try again."}

  defp flash_for_synced(%{order: %Order{}}),
    do: {:info, "Your order status has been updated."}

  defp flash_for_synced(_synced),
    do: {:info, "Billing status has been updated."}
end
