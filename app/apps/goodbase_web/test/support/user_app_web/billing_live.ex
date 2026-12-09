defmodule UserAppWeb.BillingLive do
  @moduledoc "A user app's admin page."
  use GoodBaseWeb, :live_view

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Billing" active={:billing}>
      <p id="billing-page">Billing</p>
    </Layouts.admin>
    """
  end
end
