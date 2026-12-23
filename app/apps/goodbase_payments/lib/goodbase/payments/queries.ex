defmodule GoodBase.Payments.Queries do
  @moduledoc """
  Read-only queries assembling billing summaries, mirrored invoice lists, and
  localized plan catalogs for LiveViews and admin panels.
  """

  import Ecto.Query

  alias GoodBase.AccountProfiles.Store, as: ProfileStore
  alias GoodBase.Accounts.AccountUser
  alias GoodBase.Payments

  alias GoodBase.Payments.{
    Catalog,
    Credits,
    Invoice,
    Money,
    Order,
    Orders,
    PriceCache,
    Status,
    Subscription
  }

  alias GoodBase.Repo

  @default_invoice_limit 25

  @doc """
  Builds a read-only billing summary map for `account_id`.

  Options:
  - `:config` — payments catalog config override
  - `:now` — `%DateTime{}` override for `access?/2`
  - `:invoice_limit` — maximum mirrored invoices returned (default `25`)
  - `:invoice_offset` — pagination offset for mirrored invoices (default `0`)
  """
  @spec account_billing_summary(String.t(), keyword()) :: map()
  def account_billing_summary(account_id, opts \\ []) when is_binary(account_id) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    limit = Keyword.get(opts, :invoice_limit, @default_invoice_limit)
    offset = Keyword.get(opts, :invoice_offset, 0)

    customer = Payments.customer_for_account(account_id)
    subscription = latest_subscription(account_id)
    live_sub = if subscription && Status.live?(subscription.status), do: subscription, else: nil

    access? =
      Status.access?(
        live_sub,
        now,
        past_due_grace_days: Keyword.get(config, :past_due_grace_days, 7)
      )

    active_plan = resolve_active_plan(live_sub, access?, config)
    invoices = list_invoices(account_id, limit: limit, offset: offset)

    open_invoice =
      Enum.find(invoices, &(&1.status == "open" and is_binary(&1.hosted_invoice_url)))

    orders = Orders.list_orders(account_id, limit: Keyword.get(opts, :order_limit, 25))

    credits =
      Credits.summary(account_id,
        config: config,
        limit: Keyword.get(opts, :credit_limit, 25)
      )

    %{
      customer: customer,
      subscription: subscription,
      live_subscription: live_sub,
      status: if(subscription, do: subscription.status, else: :none),
      access?: access?,
      active_plan: active_plan,
      seat_count: count_active_seats(account_id),
      assigned_profile: assigned_profile_key(account_id),
      invoices: invoices,
      open_invoice: open_invoice,
      orders: orders,
      credits: credits,
      currencies: Catalog.currencies(config),
      default_currency: Catalog.default_currency(config)
    }
  end

  @doc """
  Lightweight read for `GoodBase.PaymentsWeb.TopBar`: fetches only the latest
  subscription status, and only fetches the newest open invoice URL when that
  status is `:past_due`.
  """
  @spec top_bar_banner_state(String.t()) :: %{
          status: atom(),
          hosted_invoice_url: String.t() | nil
        }
  def top_bar_banner_state(account_id) when is_binary(account_id) do
    status =
      from(s in Subscription,
        where: s.account_id == ^account_id,
        order_by: [desc: s.inserted_at],
        limit: 1,
        select: s.status
      )
      |> Repo.one() || :none

    hosted_invoice_url =
      if status == :past_due do
        from(i in Invoice,
          where:
            i.account_id == ^account_id and i.status == "open" and
              not is_nil(i.hosted_invoice_url) and i.hosted_invoice_url != "",
          order_by: [desc: i.period_end, desc: i.inserted_at],
          limit: 1,
          select: i.hosted_invoice_url
        )
        |> Repo.one()
      else
        nil
      end

    %{status: status, hosted_invoice_url: hosted_invoice_url}
  end

  @doc """
  Returns the count of unlocked human memberships (`AccountUser`s) in `account_id`.
  """
  @spec count_active_seats(String.t()) :: non_neg_integer()
  def count_active_seats(account_id) when is_binary(account_id) do
    from(au in AccountUser,
      where: au.account_id == ^account_id and is_nil(au.locked_at),
      select: count(au.id)
    )
    |> Repo.one() || 0
  end

  @doc "Lists mirrored invoices for `account_id`, newest first."
  @spec list_invoices(String.t(), keyword()) :: [Invoice.t()]
  def list_invoices(account_id, opts \\ []) when is_binary(account_id) do
    limit = Keyword.get(opts, :limit, @default_invoice_limit)
    offset = Keyword.get(opts, :offset, 0)

    from(i in Invoice,
      where: i.account_id == ^account_id,
      order_by: [desc: i.period_end, desc: i.inserted_at],
      limit: ^limit,
      offset: ^offset
    )
    |> Repo.all()
  end

  @doc """
  Formats visible plans from `Catalog` for display in `currency` and `interval`
  (`:monthly` or `:annual`), reading localized minor-unit amounts from
  `PriceCache`.
  """
  @spec catalog_for_currency(String.t(), :monthly | :annual, keyword()) :: [map()]
  def catalog_for_currency(currency, interval \\ :monthly, config \\ Payments.config())
      when interval in [:monthly, :annual] do
    code = Money.normalize_currency(currency)
    free_key = config |> Catalog.free_plan() |> then(&(&1 && &1.key))

    config
    |> Catalog.visible_plans()
    |> Enum.map(fn plan ->
      price_set = if interval == :annual, do: plan.annual, else: plan.prices
      base_amount = resolve_formatted_price(price_set && price_set.base, code)
      seat_amount = resolve_formatted_price(price_set && price_set.seat, code)

      %{
        key: plan.key,
        name: plan.name,
        profile: plan.profile,
        free?: plan.key == free_key,
        contact: plan.contact,
        seats: plan.seats,
        trial_days: plan.trial_days,
        has_annual?: not is_nil(plan.annual),
        checkout_ready?: PriceCache.plan_checkout_ready?(plan.key, interval, config),
        base_price: base_amount,
        seat_price: seat_amount
      }
    end)
  end

  @doc """
  Formats visible one-time products and credit packs from `Catalog` for display
  in `currency`, reading localized minor-unit amounts from `PriceCache`.
  """
  @spec products_for_currency(String.t(), keyword()) :: [map()]
  def products_for_currency(currency, config \\ Payments.config()) do
    code = Money.normalize_currency(currency)

    config
    |> Catalog.visible_products()
    |> Enum.map(fn product ->
      %{
        key: product.key,
        name: product.name,
        credits: product.credits,
        bonus_credits: product.bonus_credits,
        total_credits: Catalog.Product.total_credits(product),
        credit_pack?: not is_nil(product.credits),
        price: resolve_formatted_price(product.price, code),
        checkout_ready?: PriceCache.product_checkout_ready?(product.key, config)
      }
    end)
  end

  @doc "Formats an order's display amount, preferring presentment currency when present."
  @spec format_order_amount(Order.t()) :: String.t()
  def format_order_amount(%Order{
        presentment_currency: currency,
        presentment_amount: amount
      })
      when is_binary(currency) and is_integer(amount) do
    Money.format(amount, currency)
  end

  def format_order_amount(%Order{amount_total: amount, currency: currency})
      when is_integer(amount) and is_binary(currency) do
    Money.format(amount, currency)
  end

  @doc "Formats an invoice's display amount, preferring presentment currency when present."
  @spec format_invoice_amount(Invoice.t()) :: String.t()
  def format_invoice_amount(%Invoice{
        presentment_currency: currency,
        presentment_amount: amount
      })
      when is_binary(currency) and is_integer(amount) do
    Money.format(amount, currency)
  end

  def format_invoice_amount(%Invoice{status: "paid", amount_paid: paid, currency: currency})
      when is_integer(paid) and is_binary(currency) do
    Money.format(paid, currency)
  end

  def format_invoice_amount(%Invoice{amount_due: due, currency: currency})
      when is_integer(due) and is_binary(currency) do
    Money.format(due, currency)
  end

  defp latest_subscription(account_id) do
    Payments.live_subscription(account_id) ||
      from(s in Subscription,
        where: s.account_id == ^account_id,
        order_by: [desc: s.inserted_at],
        preload: [:items],
        limit: 1
      )
      |> Repo.one()
  end

  defp resolve_active_plan(%Subscription{plan_key: plan_key}, true, config)
       when is_binary(plan_key) do
    case Catalog.fetch_plan(plan_key, config) do
      {:ok, plan} -> plan
      :error -> Catalog.free_plan(config)
    end
  end

  defp resolve_active_plan(_sub, _access?, config), do: Catalog.free_plan(config)

  defp assigned_profile_key(account_id) do
    case ProfileStore.profile(account_id) do
      %{key: key} -> key
      _ -> nil
    end
  end

  defp resolve_formatted_price(nil, _currency), do: nil

  defp resolve_formatted_price(lookup_key, currency) do
    case PriceCache.price_for_currency(lookup_key, currency) do
      {:ok, %{unit_amount: amount, currency: code}} when is_integer(amount) ->
        Money.format(amount, code)

      _ ->
        nil
    end
  end
end
