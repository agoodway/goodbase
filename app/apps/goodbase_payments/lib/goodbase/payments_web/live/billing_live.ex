defmodule GoodBase.PaymentsWeb.BillingLive do
  @moduledoc """
  Account billing LiveView mounted at `/dashboard/accounts/:account_slug/billing`.
  """
  use GoodBase.PaymentsWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: "Billing")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.header>Billing</.header>
    """
  end
end
