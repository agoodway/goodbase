defmodule GoodBase.Payments.Stripe.Provider do
  @moduledoc """
  `GoodBase.Payments.Provider` implementation backed by `GoodBase.Payments.Stripe.Client`.
  """

  @behaviour GoodBase.Payments.Provider

  alias GoodBase.Payments.Stripe.Client

  @impl true
  def create_customer(params, opts \\ []) do
    Client.post("/v1/customers", params, opts)
  end

  @impl true
  def create_checkout_session(params, opts \\ []) do
    Client.post("/v1/checkout/sessions", params, opts)
  end

  @impl true
  def expire_checkout_session(session_id, opts \\ []) when is_binary(session_id) do
    Client.post(
      "/v1/checkout/sessions/" <> URI.encode_www_form(session_id) <> "/expire",
      %{},
      opts
    )
  end

  @impl true
  def create_portal_session(params, opts \\ []) do
    Client.post("/v1/billing_portal/sessions", params, opts)
  end

  @impl true
  def fetch_resource(path, opts \\ []) do
    Client.get(path, opts)
  end

  @impl true
  def fetch_event(event_id, opts \\ []) when is_binary(event_id) do
    Client.get("/v2/core/events/" <> URI.encode_www_form(event_id), opts)
  end

  @impl true
  def list_events(params, opts \\ []) do
    Client.list_v2_events(params, opts)
  end

  @impl true
  def fetch_prices_by_lookup_keys(lookup_keys, opts \\ []) do
    Client.fetch_prices_by_lookup_keys(lookup_keys, opts)
  end

  @impl true
  def update_subscription_item(item_id, params, opts \\ []) when is_binary(item_id) do
    Client.post("/v1/subscription_items/" <> URI.encode_www_form(item_id), params, opts)
  end

  @impl true
  def pay_invoice(invoice_id, params \\ %{}, opts \\ []) when is_binary(invoice_id) do
    Client.post("/v1/invoices/" <> URI.encode_www_form(invoice_id) <> "/pay", params, opts)
  end

  @impl true
  def record_meter_event(params, opts \\ []) when is_map(params) do
    Client.post("/v2/billing/meter_events", params, opts)
  end
end
