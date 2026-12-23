defmodule GoodBase.Payments.Catalog do
  @moduledoc """
  Reads and validates the plan catalog from `config :goodbase_payments, GoodBase.Payments`.

  Plans are declared as config-as-code keyed by Stripe price lookup keys so the
  same configuration works across sandbox and live environments without
  per-environment price IDs.
  """

  alias GoodBase.Payments.Money

  @currency_regex ~r/^[a-z]{3}$/
  @seat_modes [nil, :auto, :capped]
  @proration_behaviors ["create_prorations", "none", "always_invoice"]

  defmodule Plan do
    @moduledoc "Normalized plan entry from `GoodBase.Payments.Catalog`."

    @type price_set :: %{
            base: String.t() | nil,
            seat: String.t() | nil,
            metered: %{optional(String.t()) => String.t()},
            addons: [String.t()]
          }

    @type t :: %__MODULE__{
            key: String.t(),
            name: String.t(),
            profile: String.t(),
            prices: price_set(),
            annual: price_set() | nil,
            seats: :auto | :capped | nil,
            proration_behavior: String.t(),
            trial_days: pos_integer() | nil,
            contact: String.t() | nil,
            hidden: boolean()
          }

    @enforce_keys [:key, :name, :profile]
    defstruct [
      :key,
      :name,
      :profile,
      prices: %{base: nil, seat: nil, metered: %{}, addons: []},
      annual: nil,
      seats: nil,
      proration_behavior: "create_prorations",
      trial_days: nil,
      contact: nil,
      hidden: false
    ]
  end

  defmodule Product do
    @moduledoc "Normalized one-time product or credit pack entry from `GoodBase.Payments.Catalog`."

    @type t :: %__MODULE__{
            key: String.t(),
            name: String.t(),
            price: String.t(),
            credits: pos_integer() | nil,
            bonus_credits: non_neg_integer(),
            hidden: boolean()
          }

    @enforce_keys [:key, :name, :price]
    defstruct [
      :key,
      :name,
      :price,
      credits: nil,
      bonus_credits: 0,
      hidden: false
    ]

    @doc "Returns the total credits granted per unit (base + bonus), or `0` for non-credit products."
    @spec total_credits(t()) :: non_neg_integer()
    def total_credits(%__MODULE__{credits: nil}), do: 0

    def total_credits(%__MODULE__{credits: credits, bonus_credits: bonus}),
      do: credits + (bonus || 0)
  end

  @type lookup_entry ::
          %{
            plan_key: String.t(),
            interval: :monthly | :annual,
            role: :base | :seat | :metered | :addon,
            usage_key: String.t() | nil
          }
          | %{
              product_key: String.t(),
              role: :one_time
            }

  @doc "Validates the active `:goodbase_payments` catalog configuration."
  @spec validate!() :: :ok
  def validate!, do: validate!(GoodBase.Payments.config())

  @doc "Validates a catalog configuration keyword list, raising `ArgumentError` on errors."
  @spec validate!(keyword()) :: :ok
  def validate!(config) when is_list(config) do
    default_currency =
      validate_currency!(Keyword.get(config, :default_currency, "usd"), :default_currency)

    currencies =
      validate_currencies!(Keyword.get(config, :currencies, [default_currency]), default_currency)

    _ = currencies

    plans = build_plans!(Keyword.get(config, :plans, []))
    products = build_products!(Keyword.get(config, :products, []))
    validate_free_plan!(Keyword.get(config, :free_plan), plans)
    _ = build_lookup_index!(plans, products)
    validate_grace_days!(Keyword.get(config, :past_due_grace_days, 7))
    validate_credits_config!(Keyword.get(config, :credits, []))
    :ok
  end

  @doc "Returns the configured default currency code (lowercase ISO 4217)."
  @spec default_currency(keyword()) :: String.t()
  def default_currency(config \\ GoodBase.Payments.config()) do
    validate_currency!(Keyword.get(config, :default_currency, "usd"), :default_currency)
  end

  @doc "Returns the configured explicit multi-currency list (lowercase ISO 4217)."
  @spec currencies(keyword()) :: [String.t()]
  def currencies(config \\ GoodBase.Payments.config()) do
    default = default_currency(config)
    validate_currencies!(Keyword.get(config, :currencies, [default]), default)
  end

  @doc "Returns all configured plans, including `hidden: true` grandfathered plans."
  @spec plans(keyword()) :: [Plan.t()]
  def plans(config \\ GoodBase.Payments.config()) do
    build_plans!(Keyword.get(config, :plans, []))
  end

  @doc "Returns all plans visible for new checkout (excludes `hidden: true`)."
  @spec visible_plans(keyword()) :: [Plan.t()]
  def visible_plans(config \\ GoodBase.Payments.config()) do
    config |> plans() |> Enum.reject(& &1.hidden)
  end

  @doc "Fetches a plan by key (string or atom)."
  @spec fetch_plan(String.t() | atom(), keyword()) :: {:ok, Plan.t()} | :error
  def fetch_plan(key, config \\ GoodBase.Payments.config()) do
    normalized = to_key(key)

    case Enum.find(plans(config), &(&1.key == normalized)) do
      %Plan{} = plan -> {:ok, plan}
      nil -> :error
    end
  end

  @doc "Returns the configured free plan struct, or `nil` when none is configured."
  @spec free_plan(keyword()) :: Plan.t() | nil
  def free_plan(config \\ GoodBase.Payments.config()) do
    case Keyword.get(config, :free_plan) do
      nil ->
        nil

      key ->
        case fetch_plan(key, config) do
          {:ok, plan} -> plan
          :error -> nil
        end
    end
  end

  @doc "Returns all configured one-time products, including `hidden: true` entries."
  @spec products(keyword()) :: [Product.t()]
  def products(config \\ GoodBase.Payments.config()) do
    build_products!(Keyword.get(config, :products, []))
  end

  @doc "Returns all visible one-time products (excludes `hidden: true`)."
  @spec visible_products(keyword()) :: [Product.t()]
  def visible_products(config \\ GoodBase.Payments.config()) do
    config |> products() |> Enum.reject(& &1.hidden)
  end

  @doc "Returns visible one-time products that grant prepaid credits."
  @spec credit_packs(keyword()) :: [Product.t()]
  def credit_packs(config \\ GoodBase.Payments.config()) do
    config |> visible_products() |> Enum.filter(&(not is_nil(&1.credits)))
  end

  @doc "Fetches a one-time product by key (string or atom)."
  @spec fetch_product(String.t() | atom(), keyword()) :: {:ok, Product.t()} | :error
  def fetch_product(key, config \\ GoodBase.Payments.config()) do
    normalized = to_key(key)

    case Enum.find(products(config), &(&1.key == normalized)) do
      %Product{} = product -> {:ok, product}
      nil -> :error
    end
  end

  @doc "Returns the configured low-credit notification threshold, or `nil` when disabled."
  @spec low_credit_threshold(keyword()) :: non_neg_integer() | nil
  def low_credit_threshold(config \\ GoodBase.Payments.config()) do
    credits_cfg = Keyword.get(config, :credits, [])
    validate_credits_config!(credits_cfg)
    Keyword.get(credits_cfg, :low_balance_threshold)
  end

  @doc "Returns every Stripe price lookup key referenced across all configured plans and products."
  @spec lookup_keys(keyword()) :: [String.t()]
  def lookup_keys(config \\ GoodBase.Payments.config()) do
    config
    |> lookup_key_index()
    |> Map.keys()
    |> Enum.sort()
  end

  @doc "Returns a map from Stripe lookup key to its plan or one-time product metadata."
  @spec lookup_key_index(keyword()) :: %{optional(String.t()) => lookup_entry()}
  def lookup_key_index(config \\ GoodBase.Payments.config()) do
    build_lookup_index!(plans(config), products(config))
  end

  @doc "Returns the lookup keys required to start checkout for `plan` at `interval` (`:monthly` or `:annual`)."
  @spec plan_lookup_keys(Plan.t(), :monthly | :annual) :: [String.t()]
  def plan_lookup_keys(%Plan{} = plan, interval \\ :monthly)
      when interval in [:monthly, :annual] do
    set = if interval == :annual, do: plan.annual, else: plan.prices

    case set do
      nil ->
        []

      %{base: base, seat: seat, metered: metered} ->
        ([base, seat] ++ Map.values(metered))
        |> Enum.reject(&is_nil/1)
    end
  end

  defp build_plans!(plans) when is_list(plans) do
    plans
    |> Enum.map(&build_plan!/1)
    |> ensure_unique_plan_keys!()
  end

  defp build_plans!(other) do
    raise ArgumentError, "expected :plans to be a keyword list, got: #{inspect(other)}"
  end

  defp build_plan!({raw_key, opts})
       when (is_atom(raw_key) or is_binary(raw_key)) and is_list(opts) do
    key = to_key(raw_key)

    if key == "" do
      raise ArgumentError, "plan key must be a non-empty string or atom"
    end

    profile = validate_required_string!(opts[:profile], "plan #{inspect(key)} :profile")
    name = opts[:name] || Phoenix.Naming.humanize(key)
    seats = validate_seats!(opts[:seats], key)

    proration =
      validate_proration!(Keyword.get(opts, :proration_behavior, "create_prorations"), key)

    trial_days = validate_trial_days!(opts[:trial_days], key)
    contact = validate_optional_string!(opts[:contact], "plan #{inspect(key)} :contact")
    hidden = validate_boolean!(Keyword.get(opts, :hidden, false), "plan #{inspect(key)} :hidden")
    prices = validate_price_set!(Keyword.get(opts, :prices, []), key, :prices)
    annual = if opts[:annual], do: validate_price_set!(opts[:annual], key, :annual), else: nil
    validate_seat_prices!(key, seats, contact, prices, annual)

    %Plan{
      key: key,
      name: validate_required_string!(name, "plan #{inspect(key)} :name"),
      profile: profile,
      prices: prices,
      annual: annual,
      seats: seats,
      proration_behavior: proration,
      trial_days: trial_days,
      contact: contact,
      hidden: hidden
    }
  end

  defp build_plan!(other) do
    raise ArgumentError, "invalid plan entry: #{inspect(other)}"
  end

  defp ensure_unique_plan_keys!(plans) do
    dups =
      plans
      |> Enum.map(& &1.key)
      |> Enum.frequencies()
      |> Enum.filter(fn {_k, count} -> count > 1 end)
      |> Enum.map(&elem(&1, 0))

    if dups != [] do
      raise ArgumentError, "duplicate plan keys in payments catalog: #{inspect(dups)}"
    end

    plans
  end

  defp validate_price_set!(entries, plan_key, field) when is_list(entries) do
    base = validate_optional_string!(entries[:base], "plan #{inspect(plan_key)} #{field}.base")
    seat = validate_optional_string!(entries[:seat], "plan #{inspect(plan_key)} #{field}.seat")
    metered = validate_metered!(Keyword.get(entries, :metered, []), plan_key, field)
    addons = validate_addons!(Keyword.get(entries, :addons, []), plan_key, field)

    %{base: base, seat: seat, metered: metered, addons: addons}
  end

  defp validate_price_set!(other, plan_key, field) do
    raise ArgumentError,
          "plan #{inspect(plan_key)} #{inspect(field)} must be a keyword list, got: #{inspect(other)}"
  end

  defp validate_seat_prices!(_plan_key, seats, _contact, _prices, _annual)
       when seats in [nil, :none],
       do: :ok

  defp validate_seat_prices!(_plan_key, _seats, contact, _prices, _annual)
       when is_binary(contact),
       do: :ok

  defp validate_seat_prices!(plan_key, seats, nil, prices, annual)
       when seats in [:auto, :capped] do
    ensure_interval_seat_price!(plan_key, seats, :prices, prices)

    if annual do
      ensure_interval_seat_price!(plan_key, seats, :annual, annual)
    end

    :ok
  end

  defp ensure_interval_seat_price!(plan_key, seats, field, price_set) do
    has_any_price? =
      not is_nil(price_set.base) or not is_nil(price_set.seat) or
        map_size(price_set.metered) > 0 or price_set.addons != []

    if has_any_price? and is_nil(price_set.seat) do
      raise ArgumentError,
            "plan #{inspect(plan_key)} configures seats: #{inspect(seats)} but #{field}.seat is missing"
    end
  end

  defp validate_metered!(entries, plan_key, field) when is_list(entries) or is_map(entries) do
    Map.new(entries, fn {usage_key, lookup_key} ->
      {
        validate_required_string!(
          to_key(usage_key),
          "plan #{inspect(plan_key)} #{field}.metered key"
        ),
        validate_required_string!(
          lookup_key,
          "plan #{inspect(plan_key)} #{field}.metered lookup key"
        )
      }
    end)
  end

  defp validate_metered!(other, plan_key, field) do
    raise ArgumentError,
          "plan #{inspect(plan_key)} #{field}.metered must be a keyword list or map, got: #{inspect(other)}"
  end

  defp validate_addons!(addons, plan_key, field) when is_list(addons) do
    Enum.map(addons, fn key ->
      validate_required_string!(key, "plan #{inspect(plan_key)} #{field}.addons entry")
    end)
  end

  defp validate_addons!(other, plan_key, field) do
    raise ArgumentError,
          "plan #{inspect(plan_key)} #{field}.addons must be a list of strings, got: #{inspect(other)}"
  end

  defp build_products!(products) when is_list(products) do
    products
    |> Enum.map(&build_product!/1)
    |> ensure_unique_product_keys!()
  end

  defp build_products!(other) do
    raise ArgumentError, "expected :products to be a keyword list, got: #{inspect(other)}"
  end

  defp build_product!({raw_key, opts})
       when (is_atom(raw_key) or is_binary(raw_key)) and is_list(opts) do
    key = to_key(raw_key)

    if key == "" do
      raise ArgumentError, "product key must be a non-empty string or atom"
    end

    name = opts[:name] || Phoenix.Naming.humanize(key)
    price = validate_required_string!(opts[:price], "product #{inspect(key)} :price")
    credits = validate_optional_pos_int!(opts[:credits], "product #{inspect(key)} :credits")

    bonus_credits =
      validate_bonus_credits!(Keyword.get(opts, :bonus_credits, 0), credits, key)

    hidden =
      validate_boolean!(Keyword.get(opts, :hidden, false), "product #{inspect(key)} :hidden")

    %Product{
      key: key,
      name: validate_required_string!(name, "product #{inspect(key)} :name"),
      price: price,
      credits: credits,
      bonus_credits: bonus_credits,
      hidden: hidden
    }
  end

  defp build_product!(other) do
    raise ArgumentError, "invalid product entry: #{inspect(other)}"
  end

  defp ensure_unique_product_keys!(products) do
    dups =
      products
      |> Enum.map(& &1.key)
      |> Enum.frequencies()
      |> Enum.filter(fn {_k, count} -> count > 1 end)
      |> Enum.map(&elem(&1, 0))

    if dups != [] do
      raise ArgumentError, "duplicate product keys in payments catalog: #{inspect(dups)}"
    end

    products
  end

  defp build_lookup_index!(plans, products) do
    plan_index =
      Enum.reduce(plans, %{}, fn plan, acc ->
        acc
        |> add_price_set!(plan.key, :monthly, plan.prices)
        |> add_price_set!(plan.key, :annual, plan.annual)
      end)

    Enum.reduce(products, plan_index, fn product, map ->
      case Map.fetch(map, product.price) do
        {:ok, _existing} ->
          raise ArgumentError,
                "duplicate Stripe lookup key #{inspect(product.price)} in product #{inspect(product.key)}"

        :error ->
          Map.put(map, product.price, %{product_key: product.key, role: :one_time})
      end
    end)
  end

  defp add_price_set!(acc, _plan_key, _interval, nil), do: acc

  defp add_price_set!(acc, plan_key, interval, set) do
    entries =
      [
        if(set.base,
          do: {set.base, %{plan_key: plan_key, interval: interval, role: :base, usage_key: nil}}
        ),
        if(set.seat,
          do: {set.seat, %{plan_key: plan_key, interval: interval, role: :seat, usage_key: nil}}
        )
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(
        Enum.map(set.metered, fn {usage_key, lookup_key} ->
          {lookup_key,
           %{plan_key: plan_key, interval: interval, role: :metered, usage_key: usage_key}}
        end)
      )
      |> Kernel.++(
        Enum.map(set.addons, fn lookup_key ->
          {lookup_key, %{plan_key: plan_key, interval: interval, role: :addon, usage_key: nil}}
        end)
      )

    Enum.reduce(entries, acc, fn {lookup_key, entry}, map ->
      case Map.fetch(map, lookup_key) do
        {:ok, existing} ->
          raise ArgumentError,
                "duplicate Stripe lookup key #{inspect(lookup_key)} in plans #{inspect(existing.plan_key)} and #{inspect(plan_key)}"

        :error ->
          Map.put(map, lookup_key, entry)
      end
    end)
  end

  defp validate_free_plan!(nil, _plans), do: :ok

  defp validate_free_plan!(key, plans) do
    normalized = to_key(key)

    if Enum.any?(plans, &(&1.key == normalized)) do
      :ok
    else
      raise ArgumentError,
            "configured :free_plan #{inspect(key)} is not present in :plans"
    end
  end

  defp validate_currency!(value, label) when is_binary(value) or is_atom(value) do
    code = Money.normalize_currency(value)

    if Regex.match?(@currency_regex, code) do
      code
    else
      raise ArgumentError, "invalid #{label}: #{inspect(value)} (expected 3-letter ISO currency)"
    end
  end

  defp validate_currency!(value, label) do
    raise ArgumentError, "invalid #{label}: #{inspect(value)}"
  end

  defp validate_currencies!(currencies, default_currency)
       when is_list(currencies) and currencies != [] do
    normalized =
      currencies
      |> Enum.map(&validate_currency!(&1, :currencies))
      |> Enum.uniq()

    unless default_currency in normalized do
      raise ArgumentError,
            "configured :default_currency #{inspect(default_currency)} must be included in :currencies #{inspect(normalized)}"
    end

    normalized
  end

  defp validate_currencies!(other, _default_currency) do
    raise ArgumentError,
          ":currencies must be a non-empty list of currency codes, got: #{inspect(other)}"
  end

  defp validate_seats!(mode, _key) when mode in @seat_modes, do: mode

  defp validate_seats!(mode, key) do
    raise ArgumentError,
          "plan #{inspect(key)} :seats must be nil, :auto, or :capped, got: #{inspect(mode)}"
  end

  defp validate_proration!(behavior, _key) when behavior in @proration_behaviors, do: behavior

  defp validate_proration!(behavior, key) do
    raise ArgumentError,
          "plan #{inspect(key)} :proration_behavior must be one of #{inspect(@proration_behaviors)}, got: #{inspect(behavior)}"
  end

  defp validate_trial_days!(nil, _key), do: nil
  defp validate_trial_days!(days, _key) when is_integer(days) and days > 0, do: days

  defp validate_trial_days!(days, key) do
    raise ArgumentError,
          "plan #{inspect(key)} :trial_days must be nil or a positive integer, got: #{inspect(days)}"
  end

  defp validate_grace_days!(days) when is_integer(days) and days >= 0, do: :ok

  defp validate_grace_days!(days) do
    raise ArgumentError,
          ":past_due_grace_days must be a non-negative integer, got: #{inspect(days)}"
  end

  defp validate_credits_config!(cfg) when is_list(cfg) do
    case Keyword.get(cfg, :low_balance_threshold) do
      nil ->
        :ok

      n when is_integer(n) and n >= 0 ->
        :ok

      other ->
        raise ArgumentError,
              ":credits :low_balance_threshold must be nil or a non-negative integer, got: #{inspect(other)}"
    end
  end

  defp validate_credits_config!(other) do
    raise ArgumentError, ":credits must be a keyword list, got: #{inspect(other)}"
  end

  defp validate_optional_pos_int!(nil, _label), do: nil
  defp validate_optional_pos_int!(n, _label) when is_integer(n) and n > 0, do: n

  defp validate_optional_pos_int!(other, label) do
    raise ArgumentError, "#{label} must be nil or a positive integer, got: #{inspect(other)}"
  end

  defp validate_bonus_credits!(0, _credits, _key), do: 0

  defp validate_bonus_credits!(bonus, credits, _key)
       when is_integer(bonus) and bonus > 0 and is_integer(credits) and credits > 0 do
    bonus
  end

  defp validate_bonus_credits!(bonus, nil, key) when is_integer(bonus) and bonus > 0 do
    raise ArgumentError,
          "product #{inspect(key)} :bonus_credits requires :credits to be set"
  end

  defp validate_bonus_credits!(bonus, _credits, key) do
    raise ArgumentError,
          "product #{inspect(key)} :bonus_credits must be a non-negative integer, got: #{inspect(bonus)}"
  end

  defp validate_required_string!(value, label) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" do
      raise ArgumentError, "#{label} must be a non-empty string"
    end

    trimmed
  end

  defp validate_required_string!(value, label) do
    raise ArgumentError, "#{label} must be a non-empty string, got: #{inspect(value)}"
  end

  defp validate_optional_string!(nil, _label), do: nil
  defp validate_optional_string!(value, label), do: validate_required_string!(value, label)

  defp validate_boolean!(value, _label) when is_boolean(value), do: value

  defp validate_boolean!(value, label) do
    raise ArgumentError, "#{label} must be a boolean, got: #{inspect(value)}"
  end

  defp to_key(key) when is_atom(key), do: Atom.to_string(key)
  defp to_key(key) when is_binary(key), do: String.trim(key)
end
