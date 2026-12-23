defmodule GoodBase.Payments.PriceCache do
  @moduledoc """
  Resolves configured Stripe price lookup keys (with expanded `currency_options`)
  and caches them in a node-local ETS table.

  Missing lookup keys log an error and mark only the affected plan as not ready
  for checkout rather than crashing application startup.
  """
  use GenServer

  require Logger

  alias GoodBase.Payments.{Catalog, Money, Tax}

  @table :goodbase_payments_price_cache
  @initial_retry_ms :timer.seconds(5)
  @max_retry_ms :timer.minutes(5)
  @default_refresh_interval_ms :timer.minutes(30)

  defmodule Price do
    @moduledoc "Cached Stripe price snapshot indexed by lookup key."

    @type currency_option :: %{
            unit_amount: integer() | nil,
            tax_behavior: String.t() | nil
          }

    @type t :: %__MODULE__{
            id: String.t(),
            lookup_key: String.t(),
            currency: String.t(),
            unit_amount: integer() | nil,
            interval: String.t() | nil,
            interval_count: pos_integer() | nil,
            tax_behavior: String.t() | nil,
            currency_options: %{optional(String.t()) => currency_option()}
          }

    @enforce_keys [:id, :lookup_key, :currency]
    defstruct [
      :id,
      :lookup_key,
      :currency,
      :unit_amount,
      :interval,
      :interval_count,
      :tax_behavior,
      currency_options: %{}
    ]
  end

  @doc "Starts the price cache GenServer and creates its ETS table."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Fetches every configured lookup key from the configured provider and updates
  the cache. Returns `{:ok, %{loaded: count, missing: keys}}` or `{:error, reason}`.
  """
  @spec refresh(keyword()) ::
          {:ok, %{loaded: non_neg_integer(), missing: [String.t()]}} | {:error, term()}
  def refresh(opts \\ []) do
    config = Keyword.get_lazy(opts, :config, &GoodBase.Payments.config/0)
    provider = Keyword.get_lazy(opts, :provider, &GoodBase.Payments.provider/0)

    case Catalog.lookup_keys(config) do
      [] ->
        {:ok, %{loaded: 0, missing: []}}

      lookup_keys ->
        fetch_and_cache(provider, lookup_keys, config, Keyword.drop(opts, [:config, :provider]))
    end
  end

  defp fetch_and_cache(provider, lookup_keys, config, provider_opts) do
    case provider.fetch_prices_by_lookup_keys(lookup_keys, provider_opts) do
      {:ok, raw_prices} ->
        prices = Enum.flat_map(raw_prices, &parse_price/1)
        put_prices(prices)
        missing = log_missing_keys(lookup_keys, prices)
        _ = Tax.validate_cached_prices(config: config)
        {:ok, %{loaded: length(prices), missing: missing}}

      {:error, reason} ->
        Logger.warning(
          "GoodBase.Payments.PriceCache could not refresh prices: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp log_missing_keys(lookup_keys, prices) do
    found = MapSet.new(prices, & &1.lookup_key)
    missing = Enum.reject(lookup_keys, &MapSet.member?(found, &1))

    if missing != [] do
      Logger.error(
        "GoodBase.Payments.PriceCache missing Stripe price lookup key(s): #{Enum.join(missing, ", ")}; checkout disabled for affected plan(s)"
      )
    end

    missing
  end

  @doc "Fetches a cached `%Price{}` by Stripe lookup key."
  @spec fetch(String.t()) :: {:ok, Price.t()} | :error
  def fetch(lookup_key) when is_binary(lookup_key) do
    if table_ready?() do
      case :ets.lookup(@table, {:lookup, lookup_key}) do
        [{_, %Price{} = price}] -> {:ok, price}
        _ -> :error
      end
    else
      :error
    end
  end

  @doc "Fetches a cached `%Price{}` by Stripe price ID (`price_...`)."
  @spec fetch_by_id(String.t()) :: {:ok, Price.t()} | :error
  def fetch_by_id(price_id) when is_binary(price_id) do
    if table_ready?() do
      case :ets.lookup(@table, {:id, price_id}) do
        [{_, %Price{} = price}] -> {:ok, price}
        _ -> :error
      end
    else
      :error
    end
  end

  @doc """
  Resolves the minor-unit amount, currency, and tax behavior for a cached price
  in the requested `currency`, checking `currency_options` first and falling
  back to the price's default currency when it matches.
  """
  @spec price_for_currency(Price.t() | String.t(), String.t() | atom()) ::
          {:ok,
           %{currency: String.t(), unit_amount: integer() | nil, tax_behavior: String.t() | nil}}
          | :error
  def price_for_currency(lookup_key, currency) when is_binary(lookup_key) do
    with {:ok, price} <- fetch(lookup_key) do
      price_for_currency(price, currency)
    end
  end

  def price_for_currency(%Price{} = price, currency) do
    code = Money.normalize_currency(currency)

    cond do
      Map.has_key?(price.currency_options, code) ->
        opt = Map.fetch!(price.currency_options, code)

        {:ok,
         %{
           currency: code,
           unit_amount: opt.unit_amount,
           tax_behavior: opt.tax_behavior || price.tax_behavior
         }}

      price.currency == code ->
        {:ok,
         %{
           currency: code,
           unit_amount: price.unit_amount,
           tax_behavior: price.tax_behavior
         }}

      true ->
        :error
    end
  end

  @doc """
  Returns `true` when every lookup key needed for `plan_key` at `interval`
  (`:monthly` or `:annual`) is cached and ready for checkout.
  """
  @spec plan_checkout_ready?(String.t() | atom(), :monthly | :annual, keyword()) :: boolean()
  def plan_checkout_ready?(plan_key, interval \\ :monthly, config \\ GoodBase.Payments.config()) do
    with {:ok, plan} <- Catalog.fetch_plan(plan_key, config),
         keys when keys != [] <- Catalog.plan_lookup_keys(plan, interval) do
      Enum.all?(keys, fn key -> match?({:ok, _}, fetch(key)) end)
    else
      _ -> false
    end
  end

  @doc """
  Returns `true` when the lookup key for one-time `product_key` is cached and
  ready for checkout.
  """
  @spec product_checkout_ready?(String.t() | atom(), keyword()) :: boolean()
  def product_checkout_ready?(product_key, config \\ GoodBase.Payments.config()) do
    with {:ok, product} <- Catalog.fetch_product(product_key, config),
         {:ok, _price} <- fetch(product.price) do
      true
    else
      _ -> false
    end
  end

  @doc "Stores parsed `%Price{}` structs (or raw Stripe price maps) directly in the cache."
  @spec put_prices([Price.t() | map()]) :: :ok
  def put_prices(prices) when is_list(prices) do
    ensure_table!()

    Enum.each(prices, fn
      %Price{} = price ->
        insert_price(price)

      raw when is_map(raw) ->
        for price <- parse_price(raw), do: insert_price(price)
    end)

    :ok
  end

  @doc "Clears all cached prices."
  @spec clear() :: :ok
  def clear do
    if table_ready?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  @impl true
  def init(opts) do
    ensure_table!()

    warm? = Keyword.get(opts, :warm_on_boot, false)

    state = %{
      refresh_opts: Keyword.get(opts, :refresh_opts, []),
      retry_base_ms: Keyword.get(opts, :retry_base_ms, @initial_retry_ms),
      max_retry_ms: Keyword.get(opts, :max_retry_ms, @max_retry_ms),
      refresh_interval_ms: Keyword.get(opts, :refresh_interval_ms, @default_refresh_interval_ms),
      retry_attempt: 0,
      timer_ref: nil
    }

    if warm? do
      send(self(), :warm_cache)
    end

    {:ok, state}
  end

  @impl true
  def handle_info(:warm_cache, state) do
    state = cancel_timer(state)

    case refresh(state.refresh_opts) do
      {:ok, %{missing: []}} ->
        {:noreply, schedule_next(%{state | retry_attempt: 0}, state.refresh_interval_ms)}

      {:ok, %{missing: _missing}} ->
        {:noreply, schedule_retry(state)}

      {:error, _reason} ->
        {:noreply, schedule_retry(state)}
    end
  end

  defp schedule_retry(state) do
    delay = min(state.retry_base_ms * Integer.pow(2, state.retry_attempt), state.max_retry_ms)
    schedule_next(%{state | retry_attempt: state.retry_attempt + 1}, delay)
  end

  defp schedule_next(state, delay_ms) when is_integer(delay_ms) and delay_ms > 0 do
    ref = Process.send_after(self(), :warm_cache, delay_ms)
    %{state | timer_ref: ref}
  end

  defp schedule_next(state, _delay_ms), do: %{state | timer_ref: nil}

  defp cancel_timer(%{timer_ref: ref} = state) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{state | timer_ref: nil}
  end

  defp cancel_timer(state), do: state

  defp ensure_table! do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])

      _tid ->
        @table
    end
  end

  defp table_ready?, do: :ets.whereis(@table) != :undefined

  defp insert_price(%Price{lookup_key: lookup_key, id: id} = price) do
    :ets.insert(@table, {{:lookup, lookup_key}, price})
    :ets.insert(@table, {{:id, id}, price})
  end

  defp parse_price(%{"id" => id, "lookup_key" => lookup_key, "currency" => currency} = raw)
       when is_binary(id) and is_binary(lookup_key) and lookup_key != "" and is_binary(currency) do
    recurring = map_or_empty(raw["recurring"])

    [
      %Price{
        id: id,
        lookup_key: lookup_key,
        currency: Money.normalize_currency(currency),
        unit_amount: raw["unit_amount"],
        interval: recurring["interval"],
        interval_count: recurring["interval_count"],
        tax_behavior: raw["tax_behavior"],
        currency_options: parse_currency_options(raw["currency_options"])
      }
    ]
  end

  defp parse_price(_other), do: []

  defp parse_currency_options(opts) when is_map(opts) do
    Map.new(opts, fn {code, entry} ->
      entry = map_or_empty(entry)

      {Money.normalize_currency(code),
       %{
         unit_amount: entry["unit_amount"],
         tax_behavior: entry["tax_behavior"]
       }}
    end)
  end

  defp parse_currency_options(_other), do: %{}

  defp map_or_empty(value) when is_map(value), do: value
  defp map_or_empty(_other), do: %{}
end
