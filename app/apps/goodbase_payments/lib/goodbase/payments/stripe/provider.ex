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
end
