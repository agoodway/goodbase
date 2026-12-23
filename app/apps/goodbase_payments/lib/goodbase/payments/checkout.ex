defmodule GoodBase.Payments.Checkout do
  @moduledoc """
  Creates hosted Stripe Checkout Sessions (`ui_mode: "hosted"`) and synchronizes
  completed sessions on return so the billing page is accurate before webhooks
  arrive.

  Every write guards on `billing:manage` via `Authorization.permission_transaction/3`,
  refuses impersonated scopes, and prevents starting a second recurring checkout
  while a live subscription exists.
  """

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.{Authorization, Repo}
  alias GoodBase.Payments

  alias GoodBase.Payments.{
    Audit,
    Catalog,
    Customer,
    Customers,
    Money,
    Orders,
    PriceCache,
    Sync,
    Tax
  }

  @idempotency_bucket_seconds 60
  @default_checkout_ttl_seconds 86_400

  @doc """
  Creates a hosted Stripe Checkout Session for `plan_key`.

  Options:
  - `:interval` — `:monthly` (default) or `:annual`
  - `:currency` — explicit currency code; omitted when nil (unless customer already has a locked currency) so Stripe localizes automatically
  - `:seat_quantity` — initial seat count for plans with a `:seat` price (default `1`)
  - `:return_url` / `:success_url` / `:cancel_url` — override redirect URLs
  - `:config`, `:provider`, `:now` — overrides for tests
  """
  @spec create_session(Scope.t(), String.t() | atom(), keyword()) ::
          {:ok, %{id: String.t(), url: String.t()}} | {:error, term()}
  def create_session(scope, plan_key, opts \\ [])

  def create_session(%Scope{impersonator: %{}}, _plan_key, _opts), do: {:error, :unauthorized}

  def create_session(%Scope{account: %Account{} = account} = scope, plan_key, opts) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    interval = Keyword.get(opts, :interval, :monthly)

    with {:ok, plan} <- fetch_checkout_plan(plan_key, config),
         {:ok, line_items} <- resolve_line_items(plan, interval, opts),
         {:ok, currency} <- resolve_currency(Keyword.get(opts, :currency), config),
         {:ok, :authorized} <- authorize_checkout_creation(scope, account.id),
         {:ok, customer} <- Customers.ensure_customer(scope, opts) do
      ctx = %{
        plan: plan,
        interval: interval,
        line_items: line_items,
        currency: currency,
        config: config,
        provider: provider
      }

      Sync.with_account_lock(account.id, opts, fn ->
        do_create_session(scope, account, customer, ctx, opts)
      end)
    end
  end

  def create_session(_scope, _plan_key, _opts), do: {:error, :unauthorized}

  defp authorize_checkout_creation(scope, account_id) do
    Authorization.permission_transaction(scope, "billing:manage", fn _resolved ->
      with :ok <- ensure_no_live_subscription(account_id), do: {:ok, :authorized}
    end)
  end

  @doc """
  Synchronizes a completed Checkout Session immediately when the user returns
  to `/dashboard/accounts/:slug/billing/return?session_id=...`.

  Verifies `billing:manage`, refuses impersonation, confirms the fetched session
  belongs to `scope.account`, and mirrors customer + subscription state under
  the account's sync advisory lock.
  """
  @spec complete_return(Scope.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :permanent, term()} | {:error, term()}
  def complete_return(scope, session_id, opts \\ [])

  def complete_return(%Scope{impersonator: %{}}, _session_id, _opts), do: {:error, :unauthorized}

  def complete_return(%Scope{account: %Account{} = account} = scope, session_id, opts)
      when is_binary(session_id) and session_id != "" do
    if Authorization.can?(scope, "billing:manage") do
      Sync.with_account_lock(account.id, opts, fn ->
        do_complete_return(scope, account, session_id, opts)
      end)
    else
      {:error, :unauthorized}
    end
  end

  def complete_return(_scope, _session_id, _opts), do: {:error, :invalid_session}

  defp do_complete_return(scope, account, session_id, opts) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)

    path =
      "/v1/checkout/sessions/#{URI.encode_www_form(session_id)}?expand[]=customer&expand[]=subscription&expand[]=payment_intent.latest_charge"

    req_opts = Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])

    with {:ok, session} <- provider.fetch_resource(path, req_opts),
         :ok <- verify_session_account(session, account.id),
         {:ok, synced} <- sync_returned_session(scope, account, session, opts) do
      _ = maybe_clear_completed_checkout(account.id, session)
      {:ok, synced}
    end
  end

  defp do_create_session(scope, account, customer, ctx, opts) do
    customer = Payments.customer_for_account(account.id) || customer
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    effective_currency = ctx.currency || customer.currency

    fingerprint =
      checkout_fingerprint(ctx.plan.key, ctx.interval, effective_currency, ctx.line_items)

    with :ok <- ensure_no_live_subscription(account.id) do
      reuse_or_replace_checkout(scope, account, customer, ctx, fingerprint, now, opts)
    end
  end

  defp reuse_or_replace_checkout(scope, account, customer, ctx, fingerprint, now, opts) do
    case reusable_open_checkout(customer, fingerprint, now) do
      {:reuse, existing} ->
        {:ok, existing}

      {:expire, old_session_id} ->
        with :ok <- expire_previous_session(ctx.provider, old_session_id, opts) do
          Sync.clear_open_checkout(account.id, old_session_id)
          submit_checkout_session(scope, account, customer, ctx, fingerprint, now, opts)
        end

      :none ->
        submit_checkout_session(scope, account, customer, ctx, fingerprint, now, opts)
    end
  end

  defp reusable_open_checkout(
         %Customer{
           open_checkout_session_id: id,
           open_checkout_url: url,
           open_checkout_fingerprint: stored_fp,
           open_checkout_expires_at: expires_at
         },
         fingerprint,
         now
       )
       when is_binary(id) and id != "" do
    unexpired? = is_struct(expires_at, DateTime) and DateTime.compare(expires_at, now) == :gt

    cond do
      unexpired? and stored_fp == fingerprint and is_binary(url) and url != "" ->
        {:reuse, %{id: id, url: url}}

      unexpired? ->
        {:expire, id}

      true ->
        :none
    end
  end

  defp reusable_open_checkout(_customer, _fingerprint, _now), do: :none

  defp expire_previous_session(provider, session_id, opts) do
    req_opts =
      opts
      |> Keyword.take([:secret_key, :api_version, :base_url, :req_options])
      |> Keyword.put(:idempotency_key, "checkout-expire:#{session_id}")

    case provider.expire_checkout_session(session_id, req_opts) do
      {:ok, _} -> :ok
      {:error, %{status: status}} when status in [400, 404] -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp checkout_fingerprint(plan_key, interval, currency, line_items) do
    payload =
      Enum.map_join(line_items, ",", fn item ->
        "#{item[:price]}:#{Map.get(item, :quantity, 0)}"
      end)

    raw = "#{plan_key}|#{interval}|#{currency || "auto"}|#{payload}"
    :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
  end

  defp ensure_no_live_subscription(account_id) do
    if Payments.live_subscription(account_id) == nil do
      :ok
    else
      {:error, :active_subscription_exists}
    end
  end

  defp submit_checkout_session(scope, account, customer, ctx, fingerprint, now, opts) do
    %{
      plan: plan,
      interval: interval,
      line_items: line_items,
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

    params =
      %{
        ui_mode: "hosted",
        mode: "subscription",
        customer: customer.provider_customer_id,
        client_reference_id: account.id,
        line_items: line_items,
        success_url: success_url,
        cancel_url: cancel_url,
        allow_promotion_codes: Keyword.get(checkout_cfg, :allow_promotion_codes, true),
        metadata: %{
          account_id: account.id,
          plan_key: plan.key,
          interval: Atom.to_string(interval)
        },
        subscription_data: build_subscription_data(account, plan, interval, opts)
      }
      |> maybe_put(:currency, effective_currency)
      |> Tax.apply_checkout_params(checkout_cfg)

    req_opts =
      opts
      |> Keyword.take([:secret_key, :api_version, :base_url, :req_options])
      |> Keyword.put(
        :idempotency_key,
        idempotency_key(account.id, plan.key, interval, effective_currency, opts)
      )

    with {:ok, %{"id" => id, "url" => url} = raw_session} <-
           provider.create_checkout_session(params, req_opts) do
      persist_open_checkout(customer, id, url, fingerprint, raw_session["expires_at"], now)

      Audit.checkout_started(scope, id, %{
        plan_key: plan.key,
        interval: interval,
        currency: effective_currency || "auto"
      })

      {:ok, %{id: id, url: url}}
    end
  end

  defp persist_open_checkout(customer, id, url, fingerprint, expires_at_unix, now) do
    expires_at =
      case expires_at_unix do
        ts when is_integer(ts) and ts > 0 ->
          case DateTime.from_unix(ts) do
            {:ok, dt} -> dt
            _ -> DateTime.add(now, @default_checkout_ttl_seconds, :second)
          end

        _ ->
          DateTime.add(now, @default_checkout_ttl_seconds, :second)
      end

    customer
    |> Customer.changeset(%{
      open_checkout_session_id: id,
      open_checkout_url: url,
      open_checkout_fingerprint: fingerprint,
      open_checkout_expires_at: expires_at
    })
    |> Repo.update()

    :ok
  end

  defp maybe_clear_completed_checkout(account_id, %{"id" => id, "mode" => "subscription"})
       when is_binary(id) do
    Sync.clear_open_checkout(account_id, id)
  end

  defp maybe_clear_completed_checkout(_account_id, _session), do: :ok

  defp sync_returned_session(scope, account, session, opts) do
    sync_opts = Keyword.merge(opts, account_id: account.id, actor: scope, lock: false)

    with {:ok, customer} <- maybe_sync_customer(session["customer"], sync_opts),
         {:ok, subscription} <- maybe_sync_subscription(session["subscription"], sync_opts),
         {:ok, order} <- maybe_sync_order(session, sync_opts) do
      {:ok, %{session: session, customer: customer, subscription: subscription, order: order}}
    end
  end

  defp maybe_sync_customer(customer, sync_opts) when is_map(customer),
    do: Sync.sync_customer(customer, sync_opts)

  defp maybe_sync_customer(_other, _sync_opts), do: {:ok, nil}

  defp maybe_sync_subscription(sub, sync_opts) when is_map(sub),
    do: Sync.sync_subscription(sub, sync_opts)

  defp maybe_sync_subscription(_other, _sync_opts), do: {:ok, nil}

  defp maybe_sync_order(%{"mode" => "payment"} = session, sync_opts),
    do: Orders.sync_checkout_session(session, sync_opts)

  defp maybe_sync_order(_session, _sync_opts), do: {:ok, nil}

  defp verify_session_account(session, account_id) do
    session_account_id =
      session["client_reference_id"] || get_in(session, ["metadata", "account_id"])

    if session_account_id == account_id do
      :ok
    else
      {:error, :unauthorized}
    end
  end

  defp fetch_checkout_plan(plan_key, config) do
    case Catalog.fetch_plan(plan_key, config) do
      {:ok, %{hidden: true}} -> {:error, :plan_not_available}
      {:ok, %{contact: contact}} when is_binary(contact) -> {:error, :enterprise_contact_only}
      {:ok, plan} -> {:ok, plan}
      :error -> {:error, :unknown_plan}
    end
  end

  defp resolve_line_items(plan, interval, opts) when interval in [:monthly, :annual] do
    case plan_price_set(plan, interval) do
      nil ->
        {:error, :interval_not_available}

      %{base: base_key, seat: seat_key, metered: metered_map} ->
        seat_qty = max(Keyword.get(opts, :seat_quantity, 1), 1)

        []
        |> append_lookup_item(base_key, 1)
        |> append_lookup_item(seat_key, seat_qty)
        |> append_metered_items(Map.values(metered_map))
        |> validate_line_items()
    end
  end

  defp resolve_line_items(_plan, _interval, _opts), do: {:error, :interval_not_available}

  defp plan_price_set(plan, :annual), do: plan.annual
  defp plan_price_set(plan, :monthly), do: plan.prices

  defp validate_line_items([]), do: {:error, :no_checkout_prices}

  defp validate_line_items(items) do
    case for({:missing, key} <- items, do: key) do
      [] -> {:ok, items}
      missing -> {:error, {:missing_prices, missing}}
    end
  end

  defp append_lookup_item(items, nil, _qty), do: items

  defp append_lookup_item(items, lookup_key, qty) do
    case PriceCache.fetch(lookup_key) do
      {:ok, %{id: price_id}} -> items ++ [%{price: price_id, quantity: qty}]
      :error -> items ++ [{:missing, lookup_key}]
    end
  end

  defp append_metered_items(items, lookup_keys) do
    Enum.reduce(lookup_keys, items, fn lookup_key, acc ->
      case PriceCache.fetch(lookup_key) do
        {:ok, %{id: price_id}} -> acc ++ [%{price: price_id}]
        :error -> acc ++ [{:missing, lookup_key}]
      end
    end)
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

  defp build_subscription_data(account, plan, interval, opts) do
    base = %{
      metadata: %{
        account_id: account.id,
        plan_key: plan.key,
        interval: Atom.to_string(interval)
      }
    }

    cond do
      is_integer(plan.trial_days) and plan.trial_days > 0 ->
        Map.put(base, :trial_period_days, plan.trial_days)

      metered_plan?(plan, interval) ->
        now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
        Map.put(base, :billing_cycle_anchor, next_utc_month_unix(now))

      true ->
        base
    end
  end

  defp metered_plan?(plan, interval) do
    case plan_price_set(plan, interval) do
      %{metered: metered} when map_size(metered) > 0 -> true
      _ -> false
    end
  end

  defp next_utc_month_unix(%DateTime{} = now) do
    utc = DateTime.shift_zone!(now, "Etc/UTC")
    first_next = Date.add(Date.end_of_month(DateTime.to_date(utc)), 1)
    first_next |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix()
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp billing_base_url(account, opts) do
    Keyword.get_lazy(opts, :billing_url, fn ->
      GoodBaseWeb.Endpoint.url() <> "/dashboard/accounts/#{account.slug}/billing"
    end)
  end

  defp idempotency_key(account_id, plan_key, interval, currency, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    bucket = div(DateTime.to_unix(now), @idempotency_bucket_seconds)
    "checkout:#{account_id}:#{plan_key}:#{interval}:#{currency || "auto"}:#{bucket}"
  end
end
