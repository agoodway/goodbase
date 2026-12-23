defmodule GoodBase.Payments.Provider do
  @moduledoc """
  Behaviour isolating billing provider calls behind a single Elixir contract.

  `GoodBase.Payments.Stripe.Provider` is the built-in implementation. Keeping
  provider calls behind this behaviour allows a downstream product or future
  adapter (such as Paddle or Polar) to swap providers without rewriting domain
  mirroring or UI code.
  """

  @type error :: term()

  @doc "Creates a billing customer for an account."
  @callback create_customer(params :: map(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}

  @doc "Creates a hosted checkout session."
  @callback create_checkout_session(params :: map(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}

  @doc "Expires an open hosted checkout session."
  @callback expire_checkout_session(session_id :: String.t(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}

  @doc "Creates a customer portal session (optionally with `flow_data` deep-link parameters)."
  @callback create_portal_session(params :: map(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}

  @doc "Fetches a provider resource by relative API path (such as a Stripe `related_object.url`)."
  @callback fetch_resource(path :: String.t(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}

  @doc "Fetches a complete event by provider event ID."
  @callback fetch_event(event_id :: String.t(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}

  @doc "Lists provider events for reconciliation, returning a page map with `:data` and `:next_page_url`."
  @callback list_events(params :: keyword() | map(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}

  @doc "Fetches active prices (with expanded `currency_options`) for the given lookup keys."
  @callback fetch_prices_by_lookup_keys(lookup_keys :: [String.t()], opts :: keyword()) ::
              {:ok, [map()]} | {:error, error()}

  @doc "Updates a subscription item (for example, syncing seat quantity)."
  @callback update_subscription_item(item_id :: String.t(), params :: map(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}

  @doc "Attempts to pay an open invoice immediately."
  @callback pay_invoice(invoice_id :: String.t(), params :: map(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}

  @doc "Records a billing meter event for metered usage."
  @callback record_meter_event(params :: map(), opts :: keyword()) ::
              {:ok, map()} | {:error, error()}
end
