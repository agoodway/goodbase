defmodule GoodBase.Payments.Orders do
  @moduledoc """
  One-time purchase (`mode: "payment"`) Checkout creation, order mirroring,
  refund and dispute synchronization, and automatic credit-pack fulfillment.

  Unlike recurring subscription checkout, one-time purchases are permitted
  alongside an active subscription so accounts can buy credit packs or add-ons
  at any time.
  """

  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.Authorization
  alias GoodBase.Payments

  alias GoodBase.Payments.{
    Audit,
    Catalog,
    Credits,
    Customer,
    Customers,
    Money,
    Order,
    PriceCache,
    Tax
  }

  alias GoodBase.Repo

  @idempotency_bucket_seconds 60
  @default_order_limit 25

  @doc """
  Creates a hosted Stripe Checkout Session (`mode: "payment"`) for one-time
  `product_key` (plain one-time product or prepaid credit pack).

  Options:
  - `:quantity` — positive integer quantity (default `1`)
  - `:currency` — explicit currency code; omitted when nil (unless customer already has a locked currency)
  - `:billing_url` / `:success_url` / `:cancel_url` — redirect URL overrides
  - `:config`, `:provider`, `:now` — overrides for tests
  """
  @spec create_checkout_session(Scope.t(), String.t() | atom(), keyword()) ::
          {:ok, %{id: String.t(), url: String.t()}} | {:error, term()}
  def create_checkout_session(scope, product_key, opts \\ [])

  def create_checkout_session(%Scope{impersonator: %{}}, _product_key, _opts),
    do: {:error, :unauthorized}

  def create_checkout_session(%Scope{account: %Account{} = account} = scope, product_key, opts) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)

    with {:ok, product} <- fetch_checkout_product(product_key, config),
         {:ok, quantity} <- validate_quantity(Keyword.get(opts, :quantity, 1)),
         {:ok, price} <- resolve_product_price(product),
         {:ok, currency} <- resolve_currency(Keyword.get(opts, :currency), config),
         {:ok, :authorized} <-
           Authorization.permission_transaction(scope, "billing:manage", fn _resolved ->
             {:ok, :authorized}
           end) do
      ctx = %{
        product: product,
        quantity: quantity,
        price: price,
        currency: currency,
        config: config,
        provider: provider
      }

      submit_order_checkout(scope, account, ctx, opts)
    end
  end

  def create_checkout_session(_scope, _product_key, _opts), do: {:error, :unauthorized}

  @doc "Lists mirrored one-time orders for `account_id`, newest first."
  @spec list_orders(String.t(), keyword()) :: [Order.t()]
  def list_orders(account_id, opts \\ []) when is_binary(account_id) do
    limit = Keyword.get(opts, :limit, @default_order_limit)
    offset = Keyword.get(opts, :offset, 0)

    from(o in Order,
      where: o.account_id == ^account_id,
      order_by: [desc: o.inserted_at, desc: o.id],
      limit: ^limit,
      offset: ^offset
    )
    |> Repo.all()
  end

  @doc """
  Mirrors a Stripe Checkout Session (`mode: "payment"`) into `payments_orders`
  and grants configured prepaid credits atomically when payment succeeds.

  Idempotent across return syncs and `v1.checkout.session.*` webhook replays.
  """
  @spec sync_checkout_session(map(), keyword()) ::
          {:ok, Order.t()} | {:error, :permanent, term()} | {:error, term()}
  def sync_checkout_session(session, opts \\ [])

  def sync_checkout_session(%{"id" => session_id, "mode" => "payment"} = session, opts)
      when is_binary(session_id) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    event_type = Keyword.get(opts, :event_type)
    event_id = Keyword.get(opts, :event_id)

    with {:ok, account_id} <- resolve_session_account_id(session, opts),
         {:ok, customer} <- resolve_session_customer(account_id, session),
         {:ok, product_key} <- resolve_product_key(session) do
      persist_checkout_order(%{
        session: session,
        session_id: session_id,
        account_id: account_id,
        customer: customer,
        product_key: product_key,
        event_type: event_type,
        event_id: event_id,
        config: config,
        now: now,
        opts: opts
      })
    end
  end

  def sync_checkout_session(_session, _opts), do: {:error, :permanent, :invalid_order_session}

  @doc """
  Applies a Stripe Charge refund snapshot to its mirrored `Order`, updating
  `amount_refunded` and status (`:partially_refunded` or `:refunded`) and
  proportionally clawing back any credits granted by the order.

  Returns `{:ok, :ignored}` when the charge does not belong to a mirrored
  one-time order (for example, a recurring subscription invoice charge).
  """
  @spec sync_charge_refund(map(), keyword()) :: {:ok, Order.t() | :ignored} | {:error, term()}
  def sync_charge_refund(charge, opts \\ [])

  def sync_charge_refund(%{"id" => charge_id} = charge, opts) when is_binary(charge_id) do
    pi_id = extract_id(charge["payment_intent"])

    Repo.transaction(fn ->
      do_sync_charge_refund(charge, charge_id, pi_id, opts)
    end)
  end

  def sync_charge_refund(_charge, _opts), do: {:ok, :ignored}

  defp do_sync_charge_refund(charge, charge_id, pi_id, opts) do
    case lock_order_by_payment(charge_id, pi_id) do
      nil ->
        if early_one_time_charge?(charge), do: Repo.rollback(:order_not_ready), else: :ignored

      %Order{} = order ->
        apply_charge_refund_locked!(order, charge, charge_id, opts)
    end
  end

  @doc """
  Applies a Stripe Dispute event (`v1.charge.dispute.created` or
  `v1.charge.dispute.closed`) to its mirrored `Order`.

  Derives status and proportional clawback strictly from the refetched dispute
  status so out-of-order and reconciled events stay consistent: a won dispute
  restores the order to `:paid` (or its refunded status); a lost dispute keeps
  `:disputed` and claws back credits proportional to the disputed amount plus
  prior refunds. Returns `{:ok, :ignored}` when the dispute does not match a
  mirrored one-time order.
  """
  @spec sync_dispute(map(), String.t(), keyword()) ::
          {:ok, Order.t() | :ignored} | {:error, term()}
  def sync_dispute(dispute, event_type, opts \\ [])

  def sync_dispute(%{"id" => dispute_id} = dispute, event_type, opts)
      when is_binary(dispute_id) and is_binary(event_type) do
    charge_id = extract_id(dispute["charge"])
    pi_id = extract_id(dispute["payment_intent"])

    Repo.transaction(fn ->
      case lock_order_by_payment(charge_id, pi_id) do
        nil -> :ignored
        %Order{} = order -> apply_dispute_locked!(order, dispute, event_type, opts)
      end
    end)
  end

  def sync_dispute(_dispute, _event_type, _opts), do: {:ok, :ignored}

  defp early_one_time_charge?(charge) do
    is_nil(charge["invoice"]) and
      (get_in(charge, ["metadata", "kind"]) == "one_time" or
         is_binary(get_in(charge, ["metadata", "product_key"])))
  end

  defp submit_order_checkout(scope, account, ctx, opts) do
    with {:ok, customer} <- Customers.ensure_customer(scope, opts) do
      %{
        product: product,
        quantity: quantity,
        price: price,
        currency: chosen_currency,
        config: config,
        provider: provider
      } = ctx

      effective_currency = chosen_currency || customer.currency
      checkout_cfg = Keyword.get(config, :checkout, [])
      base_url = billing_base_url(account, opts)

      success_url =
        Keyword.get(opts, :success_url) ||
          base_url <> "/return?session_id={CHECKOUT_SESSION_ID}"

      cancel_url = Keyword.get(opts, :cancel_url) || base_url

      metadata =
        %{
          account_id: account.id,
          kind: "one_time",
          product_key: product.key,
          quantity: Integer.to_string(quantity)
        }
        |> maybe_put_credit_metadata(product)

      params =
        %{
          ui_mode: "hosted",
          mode: "payment",
          customer: customer.provider_customer_id,
          client_reference_id: account.id,
          line_items: [%{price: price.id, quantity: quantity}],
          success_url: success_url,
          cancel_url: cancel_url,
          allow_promotion_codes: Keyword.get(checkout_cfg, :allow_promotion_codes, true),
          metadata: metadata,
          payment_intent_data: %{metadata: metadata}
        }
        |> maybe_put(:currency, effective_currency)
        |> Tax.apply_checkout_params(checkout_cfg)

      req_opts =
        opts
        |> Keyword.take([:secret_key, :api_version, :base_url, :req_options])
        |> Keyword.put(
          :idempotency_key,
          idempotency_key(account.id, product.key, quantity, effective_currency, opts)
        )

      with {:ok, %{"id" => id, "url" => url}} <-
             provider.create_checkout_session(params, req_opts) do
        Audit.order_checkout_started(scope, id, %{
          product_key: product.key,
          quantity: quantity,
          currency: effective_currency || "auto"
        })

        {:ok, %{id: id, url: url}}
      end
    end
  end

  defp persist_checkout_order(ctx) do
    actor = Keyword.get(ctx.opts, :actor, Audit.stripe_actor(ctx.account_id))

    {pi_id, charge_id, receipt_url, expanded_charge} =
      extract_payment_refs(ctx.session["payment_intent"])

    Repo.transaction(fn ->
      existing = lock_existing_order(ctx.session_id, pi_id)
      attrs = build_order_attrs(ctx, existing, {pi_id, charge_id, receipt_url})

      order =
        existing
        |> upsert_order!(attrs)
        |> maybe_fulfill_credits!(ctx.session, ctx.config, actor)
        |> maybe_apply_initial_charge_refund!(expanded_charge, charge_id, ctx.opts)

      Audit.order_synced(actor, order.id, %{
        product_key: order.product_key,
        status: order.status,
        amount_total: order.amount_total,
        currency: order.currency,
        credits_granted: order.credits_granted
      })

      order
    end)
  end

  defp maybe_apply_initial_charge_refund!(
         order,
         %{"amount_refunded" => refunded} = charge,
         charge_id,
         opts
       )
       when is_integer(refunded) and refunded > 0 and is_binary(charge_id) do
    apply_charge_refund_locked!(order, charge, charge_id, opts)
  end

  defp maybe_apply_initial_charge_refund!(order, _charge, _charge_id, _opts), do: order

  defp build_order_attrs(ctx, existing, {pi_id, charge_id, receipt_url}) do
    next_status = resolve_checkout_status(existing, ctx.session, ctx.event_type)
    {presentment_currency, presentment_amount} = extract_presentment(ctx.session)

    %{
      account_id: ctx.account_id,
      customer_id: ctx.customer.id,
      provider: "stripe",
      provider_checkout_session_id: ctx.session_id,
      provider_payment_intent_id: fallback(pi_id, existing, :provider_payment_intent_id),
      provider_charge_id: fallback(charge_id, existing, :provider_charge_id),
      livemode: ctx.session["livemode"] == true,
      product_key: ctx.product_key,
      status: next_status,
      currency: ctx.session["currency"] || Catalog.default_currency(ctx.config),
      amount_total: fallback(ctx.session["amount_total"], existing, :amount_total) || 0,
      amount_refunded: fallback(nil, existing, :amount_refunded) || 0,
      presentment_currency: presentment_currency,
      presentment_amount: presentment_amount,
      quantity: parse_quantity(get_in(ctx.session, ["metadata", "quantity"])),
      receipt_url: fallback(receipt_url, existing, :receipt_url),
      paid_at: resolve_paid_at(existing, next_status, ctx.now),
      last_event_id: fallback(ctx.event_id, existing, :last_event_id),
      synced_at: ctx.now
    }
  end

  defp fallback(nil, %Order{} = existing, field), do: Map.get(existing, field)
  defp fallback(nil, nil, _field), do: nil
  defp fallback(value, _existing, _field), do: value

  defp apply_charge_refund_locked!(order, charge, charge_id, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    actor = Keyword.get(opts, :actor, Audit.stripe_actor(order.account_id))
    event_id = Keyword.get(opts, :event_id)

    amount_total = max(order.amount_total, charge["amount"] || 0)
    amount_refunded = max(charge["amount_refunded"] || 0, order.amount_refunded)
    next_status = refund_status(order.status, amount_refunded, amount_total)
    refunded_at = if amount_refunded > 0, do: order.refunded_at || now, else: order.refunded_at

    updated =
      order
      |> Order.changeset(%{
        provider_charge_id: charge_id,
        amount_total: amount_total,
        amount_refunded: amount_refunded,
        status: next_status,
        receipt_url: charge["receipt_url"] || order.receipt_url,
        refunded_at: refunded_at,
        last_event_id: event_id || order.last_event_id,
        synced_at: now
      })
      |> Repo.update!()

    clawed_back = clawback_refunded_credits!(updated, amount_refunded, amount_total, actor)

    Audit.order_refunded(actor, updated.id, %{
      status: updated.status,
      amount_refunded: amount_refunded,
      amount_total: amount_total,
      credits_clawed_back: clawed_back
    })

    updated
  end

  defp apply_dispute_locked!(order, dispute, event_type, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    actor = Keyword.get(opts, :actor, Audit.stripe_actor(order.account_id))
    event_id = Keyword.get(opts, :event_id)
    dispute_status = dispute["status"]
    next_status = dispute_order_status(order, dispute_status)

    updated =
      order
      |> Order.changeset(%{
        provider_charge_id: extract_id(dispute["charge"]) || order.provider_charge_id,
        status: next_status,
        disputed_at: order.disputed_at || now,
        last_event_id: event_id || order.last_event_id,
        synced_at: now
      })
      |> Repo.update!()

    clawed_back = maybe_clawback_lost_dispute!(updated, dispute, dispute_status, actor)

    Audit.order_disputed(actor, updated.id, %{
      event_type: event_type,
      dispute_id: dispute["id"],
      dispute_status: dispute_status,
      order_status: updated.status,
      credits_clawed_back: clawed_back
    })

    updated
  end

  defp maybe_fulfill_credits!(%Order{status: :paid} = order, session, config, actor) do
    case Catalog.fetch_product(order.product_key, config) do
      {:ok, %Catalog.Product{credits: credits} = product} when is_integer(credits) ->
        grant_opts =
          [actor: actor]
          |> maybe_put_snapshot_credits(session, order.quantity)

        case Credits.grant_for_order(order, product, grant_opts) do
          {:ok, total} when total > 0 and order.credits_granted != total ->
            order |> Order.changeset(%{credits_granted: total}) |> Repo.update!()

          {:ok, _total} ->
            order

          {:error, reason} ->
            Repo.rollback(reason)
        end

      _ ->
        order
    end
  end

  defp maybe_fulfill_credits!(order, _session, _config, _actor), do: order

  defp maybe_put_snapshot_credits(opts, session, quantity) do
    meta = session["metadata"] || %{}

    opts
    |> maybe_put_int_opt(:base_credits, parse_non_neg_int(meta["credit_quantity"]), quantity)
    |> maybe_put_int_opt(:bonus_credits, parse_non_neg_int(meta["bonus_credits"]), quantity)
  end

  defp maybe_put_int_opt(opts, _key, nil, _quantity), do: opts

  defp maybe_put_int_opt(opts, key, per_unit, quantity),
    do: Keyword.put(opts, key, per_unit * quantity)

  defp parse_non_neg_int(v) when is_integer(v) and v >= 0, do: v

  defp parse_non_neg_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_non_neg_int(_), do: nil

  defp clawback_refunded_credits!(
         %Order{credits_granted: granted} = order,
         amount_refunded,
         amount_total,
         actor
       )
       when granted > 0 and amount_refunded > 0 and amount_total > 0 do
    target = proportional_credits(granted, amount_refunded, amount_total)
    key = "order:#{order.id}:refund:#{amount_refunded}"

    case Credits.clawback_for_order(order, target, key, actor: actor) do
      {:ok, delta} -> delta
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp clawback_refunded_credits!(_order, _refunded, _total, _actor), do: 0

  defp maybe_clawback_lost_dispute!(
         %Order{credits_granted: granted} = order,
         dispute,
         "lost",
         actor
       )
       when granted > 0 do
    dispute_amount =
      case dispute["amount"] do
        amt when is_integer(amt) and amt > 0 -> amt
        _ -> order.amount_total
      end

    total = max(order.amount_total, dispute_amount)
    cumulative_loss = min(order.amount_refunded + dispute_amount, total)

    target =
      if total > 0, do: proportional_credits(granted, cumulative_loss, total), else: granted

    dispute_key = dispute["id"] || "lost"
    key = "order:#{order.id}:dispute:#{dispute_key}"

    case Credits.clawback_for_order(order, target, key,
           actor: actor,
           description: "Dispute lost clawback for #{order.product_key}"
         ) do
      {:ok, delta} -> delta
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp maybe_clawback_lost_dispute!(_order, _dispute, _dispute_status, _actor), do: 0

  defp proportional_credits(granted, loss_amount, total_amount)
       when total_amount > 0 and loss_amount >= total_amount,
       do: granted

  defp proportional_credits(granted, loss_amount, total_amount) when total_amount > 0 do
    div(granted * loss_amount, total_amount)
  end

  defp resolve_checkout_status(
         %Order{status: status},
         _session,
         _event_type
       )
       when status in [:refunded, :partially_refunded, :disputed] do
    status
  end

  defp resolve_checkout_status(_existing, _session, "v1.checkout.session.async_payment_failed"),
    do: :failed

  defp resolve_checkout_status(_existing, %{"payment_status" => ps}, _event_type)
       when ps in ["paid", "no_payment_required"],
       do: :paid

  defp resolve_checkout_status(_existing, _session, _event_type), do: :pending

  defp refund_status(_current, refunded, total) when total > 0 and refunded >= total,
    do: :refunded

  defp refund_status(:disputed, _refunded, _total), do: :disputed
  defp refund_status(_current, refunded, _total) when refunded > 0, do: :partially_refunded
  defp refund_status(current, _refunded, _total), do: current

  defp dispute_order_status(order, "won") do
    cond do
      order.amount_total > 0 and order.amount_refunded >= order.amount_total -> :refunded
      order.amount_refunded > 0 -> :partially_refunded
      true -> :paid
    end
  end

  defp dispute_order_status(_order, _dispute_status), do: :disputed

  defp resolve_paid_at(%Order{paid_at: %DateTime{} = existing}, _status, _now), do: existing
  defp resolve_paid_at(_existing, :paid, now), do: now
  defp resolve_paid_at(_existing, _status, _now), do: nil

  defp upsert_order!(nil, attrs) do
    case %Order{}
         |> Order.changeset(attrs)
         |> Repo.insert(
           on_conflict: :nothing,
           conflict_target:
             {:unsafe_fragment,
              "(provider, provider_checkout_session_id) WHERE provider_checkout_session_id IS NOT NULL"}
         ) do
      {:ok, %Order{id: id} = order} when is_binary(id) ->
        order

      {:ok, _conflict_noop} ->
        case lock_existing_order(
               attrs.provider_checkout_session_id,
               attrs.provider_payment_intent_id
             ) do
          %Order{} = winner -> upsert_order!(winner, attrs)
          nil -> Repo.rollback(:order_conflict)
        end

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp upsert_order!(%Order{} = existing, attrs) do
    case existing |> Order.changeset(attrs) |> Repo.update() do
      {:ok, order} -> order
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp lock_existing_order(session_id, pi_id) do
    find_locked_order(:provider_checkout_session_id, session_id) ||
      find_locked_order(:provider_payment_intent_id, pi_id)
  end

  defp lock_order_by_payment(charge_id, pi_id) do
    find_locked_order(:provider_charge_id, charge_id) ||
      find_locked_order(:provider_payment_intent_id, pi_id)
  end

  defp find_locked_order(_field, nil), do: nil
  defp find_locked_order(_field, ""), do: nil

  defp find_locked_order(field, value) when is_binary(value) do
    Repo.one(
      from o in Order,
        where: o.provider == "stripe" and field(o, ^field) == ^value,
        lock: "FOR UPDATE"
    )
  end

  defp resolve_session_account_id(session, opts) do
    candidate =
      Keyword.get(opts, :account_id) ||
        session["client_reference_id"] ||
        get_in(session, ["metadata", "account_id"])

    with id when is_binary(id) and id != "" <- candidate,
         {:ok, uuid} <- Ecto.UUID.cast(id) do
      {:ok, uuid}
    else
      _ -> {:error, :permanent, :unknown_account}
    end
  end

  defp resolve_session_customer(account_id, session) do
    cus_id = extract_id(session["customer"])

    customer =
      Repo.get_by(Customer, account_id: account_id) ||
        (is_binary(cus_id) &&
           Repo.get_by(Customer, provider: "stripe", provider_customer_id: cus_id))

    case customer do
      %Customer{} = found -> {:ok, found}
      _ -> {:error, :permanent, :unknown_customer}
    end
  end

  defp resolve_product_key(session) do
    case get_in(session, ["metadata", "product_key"]) do
      key when is_binary(key) and key != "" -> {:ok, key}
      _ -> {:error, :permanent, :missing_product_key}
    end
  end

  defp extract_payment_refs(%{"id" => pi_id, "latest_charge" => %{"id" => ch_id} = charge}) do
    {pi_id, ch_id, charge["receipt_url"], charge}
  end

  defp extract_payment_refs(%{"id" => pi_id, "latest_charge" => ch_id}) when is_binary(ch_id) do
    {pi_id, ch_id, nil, nil}
  end

  defp extract_payment_refs(%{"id" => pi_id}), do: {pi_id, nil, nil, nil}
  defp extract_payment_refs(pi_id) when is_binary(pi_id), do: {pi_id, nil, nil, nil}
  defp extract_payment_refs(_), do: {nil, nil, nil, nil}

  defp maybe_put_credit_metadata(meta, %Catalog.Product{credits: credits, bonus_credits: bonus})
       when is_integer(credits) and credits > 0 do
    meta
    |> Map.put(:credit_quantity, Integer.to_string(credits))
    |> Map.put(:bonus_credits, Integer.to_string(bonus))
  end

  defp maybe_put_credit_metadata(meta, _product), do: meta

  defp extract_presentment(%{
         "presentment_details" => %{
           "presentment_currency" => cur,
           "presentment_amount" => amt
         }
       })
       when is_binary(cur) and is_integer(amt) do
    {cur, amt}
  end

  defp extract_presentment(_), do: {nil, nil}

  defp extract_id(%{"id" => id}) when is_binary(id) and id != "", do: id
  defp extract_id(id) when is_binary(id) and id != "", do: id
  defp extract_id(_), do: nil

  defp parse_quantity(q) when is_integer(q) and q > 0, do: q

  defp parse_quantity(q) when is_binary(q) do
    case Integer.parse(q) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp parse_quantity(_), do: 1

  defp fetch_checkout_product(product_key, config) do
    case Catalog.fetch_product(product_key, config) do
      {:ok, %{hidden: true}} -> {:error, :product_not_available}
      {:ok, product} -> {:ok, product}
      :error -> {:error, :unknown_product}
    end
  end

  defp validate_quantity(q) when is_integer(q) and q > 0, do: {:ok, q}
  defp validate_quantity(_), do: {:error, :invalid_quantity}

  defp resolve_product_price(product) do
    case PriceCache.fetch(product.price) do
      {:ok, price} -> {:ok, price}
      :error -> {:error, {:missing_prices, [product.price]}}
    end
  end

  defp resolve_currency(nil, _config), do: {:ok, nil}
  defp resolve_currency("", _config), do: {:ok, nil}

  defp resolve_currency(currency, config) do
    code = Money.normalize_currency(currency)

    if code in Catalog.currencies(config) do
      {:ok, code}
    else
      {:error, :unsupported_currency}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp billing_base_url(account, opts) do
    Keyword.get_lazy(opts, :billing_url, fn ->
      GoodBaseWeb.Endpoint.url() <> "/dashboard/accounts/#{account.slug}/billing"
    end)
  end

  defp idempotency_key(account_id, product_key, quantity, currency, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    bucket = div(DateTime.to_unix(now), @idempotency_bucket_seconds)
    "order_checkout:#{account_id}:#{product_key}:#{quantity}:#{currency || "auto"}:#{bucket}"
  end
end
