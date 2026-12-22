defmodule GoodBase.Payments.Tax do
  @moduledoc """
  Stripe Tax configuration helpers and multi-currency `tax_behavior` validation.

  When `checkout: [automatic_tax: true]` is enabled, Stripe requires every Price
  (and every explicit `currency_options` entry used for localized checkout) to
  declare `tax_behavior` (`"inclusive"` or `"exclusive"` rather than
  `"unspecified"` or `nil`). `validate_cached_prices/1` inspects cached prices
  and logs actionable warnings instead of failing at checkout time.

  Customer Portal tax ID collection is configured in the Stripe Dashboard under
  **Billing → Customer portal → Customer information → Tax IDs**.
  """

  require Logger

  alias GoodBase.Payments
  alias GoodBase.Payments.{Catalog, PriceCache}

  @valid_behaviors ["inclusive", "exclusive"]

  @type issue :: %{
          lookup_key: String.t(),
          currency: String.t(),
          tax_behavior: String.t() | nil
        }

  @doc """
  Applies configured Stripe Tax and tax-ID collection parameters to a hosted
  Checkout Session params map.
  """
  @spec apply_checkout_params(map(), keyword()) :: map()
  def apply_checkout_params(params, checkout_cfg) when is_map(params) and is_list(checkout_cfg) do
    params
    |> maybe_put_automatic_tax(Keyword.get(checkout_cfg, :automatic_tax, false))
    |> maybe_put_tax_id_collection(Keyword.get(checkout_cfg, :tax_id_collection, false))
  end

  @doc """
  Validates cached prices in `GoodBase.Payments.PriceCache` when
  `checkout: [automatic_tax: true]` is enabled.

  Returns `{:ok, []}` when Stripe Tax is disabled or every cached price and
  configured currency option specifies `"inclusive"` or `"exclusive"`, and
  `{:warning, issues}` (also emitting a `Logger.warning/1`) otherwise.
  """
  @spec validate_cached_prices(keyword()) :: {:ok, []} | {:warning, [issue()]}
  def validate_cached_prices(opts \\ []) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    checkout_cfg = Keyword.get(config, :checkout, [])

    if Keyword.get(checkout_cfg, :automatic_tax, false) do
      issues = collect_issues(config)
      maybe_log_issues(issues, Keyword.get(opts, :log, true))
      if issues == [], do: {:ok, []}, else: {:warning, issues}
    else
      {:ok, []}
    end
  end

  defp collect_issues(config) do
    currencies = Catalog.currencies(config)

    config
    |> Catalog.lookup_keys()
    |> Enum.flat_map(&issues_for_lookup_key(&1, currencies))
  end

  defp issues_for_lookup_key(lookup_key, currencies) do
    case PriceCache.fetch(lookup_key) do
      {:ok, price} -> issues_for_price(price, currencies)
      :error -> []
    end
  end

  defp issues_for_price(price, currencies) do
    base_issue =
      if price.tax_behavior in @valid_behaviors do
        []
      else
        [
          %{
            lookup_key: price.lookup_key,
            currency: price.currency,
            tax_behavior: price.tax_behavior
          }
        ]
      end

    option_issues =
      currencies
      |> Enum.reject(&(&1 == price.currency))
      |> Enum.flat_map(&option_issue(price, &1))

    base_issue ++ option_issues
  end

  defp option_issue(price, currency) do
    case Map.get(price.currency_options, currency) do
      %{tax_behavior: behavior} when behavior in @valid_behaviors ->
        []

      %{tax_behavior: behavior} ->
        [%{lookup_key: price.lookup_key, currency: currency, tax_behavior: behavior}]

      nil ->
        []
    end
  end

  defp maybe_log_issues([], _log?), do: :ok
  defp maybe_log_issues(_issues, false), do: :ok

  defp maybe_log_issues(issues, true) do
    summary =
      Enum.map_join(issues, ", ", fn %{lookup_key: key, currency: cur, tax_behavior: beh} ->
        "#{key}[#{cur}]=#{beh || "nil"}"
      end)

    Logger.warning(
      "GoodBase.Payments.Tax automatic_tax is enabled, but Stripe prices are missing tax_behavior (inclusive/exclusive): #{summary}"
    )
  end

  defp maybe_put_automatic_tax(params, true) do
    params
    |> Map.put(:automatic_tax, %{enabled: true})
    |> Map.put(:customer_update, %{address: "auto", name: "auto"})
  end

  defp maybe_put_automatic_tax(params, _), do: params

  defp maybe_put_tax_id_collection(params, true) do
    Map.put(params, :tax_id_collection, %{enabled: true})
  end

  defp maybe_put_tax_id_collection(params, _), do: params
end
