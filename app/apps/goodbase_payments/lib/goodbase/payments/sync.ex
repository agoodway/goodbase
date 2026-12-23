defmodule GoodBase.Payments.Sync do
  @moduledoc """
  Synchronizes Stripe customers, subscriptions, items, and invoices into the
  local `payments_*` tables under a per-customer/object Postgres advisory lock.

  Inside the same transaction as a subscription upsert, `Sync` updates the
  account's profile via `GoodBase.AccountProfiles.assign_system/3` (or
  `clear_system_assignment/2`), records an audit entry, and queues lifecycle
  notifications so state, entitlements, audit, and notices commit atomically.
  """

  import Ecto.Query

  alias GoodBase.{AccountProfiles, Accounts, AdvisoryLock, Repo}
  alias GoodBase.Payments

  alias GoodBase.Payments.{
    Audit,
    Catalog,
    Customer,
    Invoice,
    Money,
    Notifications,
    Order,
    PriceCache,
    Seats,
    Status,
    Subscription,
    SubscriptionItem
  }

  @doc """
  Runs `fun` under a Postgres session advisory lock keyed by `lock_key`.

  Returns `{:error, :sync_locked}` when another worker holds the lock so
  `ProcessJob` retries with backoff. Pass `lock: false` when the caller already
  holds the lock or runs inside a single-connection test transaction.
  """
  @spec with_sync_lock(String.t(), keyword(), (-> result)) ::
          result | {:error, :sync_locked | Exception.t()}
        when result: term()
  def with_sync_lock(lock_key, opts \\ [], fun)
      when is_binary(lock_key) and is_list(opts) and is_function(fun, 0) do
    if Keyword.get(opts, :lock, true) do
      case AdvisoryLock.try_run("payments:sync:" <> lock_key, fun) do
        {:ok, result} -> result
        :locked -> {:error, :sync_locked}
        {:error, exception} -> {:error, exception}
      end
    else
      fun.()
    end
  end

  @doc "Runs `fun` under the canonical per-account sync advisory lock."
  @spec with_account_lock(String.t(), keyword(), (-> result)) ::
          result | {:error, :sync_locked | Exception.t()}
        when result: term()
  def with_account_lock(account_id, opts \\ [], fun)
      when is_binary(account_id) and is_list(opts) and is_function(fun, 0) do
    with_sync_lock("account:" <> account_id, opts, fun)
  end

  @doc """
  Resolves the canonical per-account sync lock key for a fetched Stripe object,
  falling back to `fallback_key` when the account cannot be identified locally.
  """
  @spec lock_key_for_resource(map(), String.t()) :: String.t()
  def lock_key_for_resource(raw, fallback_key) when is_map(raw) and is_binary(fallback_key) do
    case resolve_lock_account_id(raw) do
      account_id when is_binary(account_id) -> "account:" <> account_id
      nil -> fallback_key
    end
  end

  @doc "Resolves the local `account_id` for a mirrored Stripe customer ID, if present."
  @spec account_id_for_customer(String.t() | nil) :: String.t() | nil
  def account_id_for_customer(provider_customer_id)
      when is_binary(provider_customer_id) and provider_customer_id != "" do
    Repo.one(
      from c in Customer,
        where: c.provider == "stripe" and c.provider_customer_id == ^provider_customer_id,
        select: c.account_id
    )
  end

  def account_id_for_customer(_), do: nil

  @doc "Clears any stored open recurring Checkout session fields for `account_id`."
  @spec clear_open_checkout(String.t(), String.t() | nil) :: :ok
  def clear_open_checkout(account_id, session_id \\ nil) when is_binary(account_id) do
    base = from(c in Customer, where: c.account_id == ^account_id)

    query =
      if is_binary(session_id) and session_id != "" do
        from(c in base, where: c.open_checkout_session_id == ^session_id)
      else
        base
      end

    Repo.update_all(query,
      set: [
        open_checkout_session_id: nil,
        open_checkout_url: nil,
        open_checkout_fingerprint: nil,
        open_checkout_expires_at: nil
      ]
    )

    :ok
  end

  defp resolve_lock_account_id(raw) do
    direct_account_id(raw) ||
      account_id_for_customer(extract_id(raw["customer"])) ||
      account_id_for_order_refs(raw)
  end

  defp direct_account_id(raw) do
    candidate = raw["client_reference_id"] || get_in(raw, ["metadata", "account_id"])

    case candidate do
      id when is_binary(id) ->
        case Ecto.UUID.cast(id) do
          {:ok, uuid} -> uuid
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp account_id_for_order_refs(raw) do
    charge_id = extract_id(raw["charge"]) || if(raw["object"] == "charge", do: raw["id"])
    pi_id = extract_id(raw["payment_intent"])

    cond do
      is_binary(charge_id) ->
        Repo.one(
          from o in Order,
            where: o.provider == "stripe" and o.provider_charge_id == ^charge_id,
            select: o.account_id
        )

      is_binary(pi_id) ->
        Repo.one(
          from o in Order,
            where: o.provider == "stripe" and o.provider_payment_intent_id == ^pi_id,
            select: o.account_id
        )

      true ->
        nil
    end
  end

  @doc """
  Upserts a mirrored `payments_customers` row from a Stripe customer map.
  """
  @spec sync_customer(map(), keyword()) ::
          {:ok, Customer.t()} | {:error, :permanent, term()} | {:error, term()}
  def sync_customer(%{"id" => provider_customer_id} = raw, opts \\ [])
      when is_binary(provider_customer_id) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    Repo.transact(fn ->
      do_sync_customer(provider_customer_id, raw, now, opts)
    end)
    |> unwrap_transaction_error()
  end

  defp do_sync_customer(provider_customer_id, raw, now, opts) do
    existing =
      Repo.one(
        from c in Customer,
          where: c.provider == "stripe" and c.provider_customer_id == ^provider_customer_id,
          lock: "FOR UPDATE"
      )

    with {:ok, account_id} <- resolve_account_id(raw, existing, opts) do
      existing =
        existing ||
          Repo.one(
            from c in Customer,
              where: c.account_id == ^account_id,
              lock: "FOR UPDATE"
          )

      attrs = build_customer_attrs(account_id, provider_customer_id, raw, existing, now)

      with {:ok, customer, created?} <- upsert_customer(existing, attrs) do
        maybe_audit_customer_created(
          created?,
          account_id,
          customer.id,
          provider_customer_id,
          opts
        )

        {:ok, customer}
      end
    end
  end

  defp build_customer_attrs(account_id, provider_customer_id, raw, existing, now) do
    deleted_at =
      if raw["deleted"] == true, do: field_or(nil, existing, :deleted_at) || now, else: nil

    %{
      account_id: account_id,
      provider: "stripe",
      provider_customer_id: provider_customer_id,
      livemode: livemode_flag(raw["livemode"], field_or(nil, existing, :livemode)),
      email: field_or(raw["email"], existing, :email),
      name: field_or(raw["name"], existing, :name),
      currency: field_or(raw["currency"], existing, :currency),
      deleted_at: deleted_at
    }
  end

  defp maybe_audit_customer_created(true, account_id, customer_id, provider_customer_id, opts) do
    Audit.customer_created(
      actor_for(account_id, opts),
      customer_id,
      %{provider_customer_id: provider_customer_id}
    )
  end

  defp maybe_audit_customer_created(
         false,
         _account_id,
         _customer_id,
         _provider_customer_id,
         _opts
       ),
       do: :ok

  @doc """
  Upserts a mirrored `payments_subscriptions` row, its `payments_subscription_items`,
  account profile assignment, audit entry, and transition notifications inside
  one database transaction.
  """
  @spec sync_subscription(map(), keyword()) ::
          {:ok, Subscription.t()} | {:error, :permanent, term()} | {:error, term()}
  def sync_subscription(%{"id" => provider_sub_id} = raw, opts \\ [])
      when is_binary(provider_sub_id) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    event_id = Keyword.get(opts, :event_id)

    with {:ok, customer} <- ensure_mirrored_customer(raw, opts),
         {:ok, items_plan} <- resolve_items_and_plan(raw, config) do
      do_sync_subscription(customer, raw, items_plan, event_id, config, now, opts)
    end
  end

  @doc """
  Upserts a mirrored `payments_invoices` row from a Stripe invoice map, and
  records audit + `payments:payment_failed` notifications when
  `event_type: "v1.invoice.payment_failed"` is supplied.
  """
  @spec sync_invoice(map(), keyword()) ::
          {:ok, Invoice.t()} | {:error, :permanent, term()} | {:error, term()}
  def sync_invoice(%{"id" => provider_invoice_id} = raw, opts \\ [])
      when is_binary(provider_invoice_id) do
    event_type = Keyword.get(opts, :event_type)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, customer} <- ensure_mirrored_customer(raw, opts) do
      subscription_id = find_subscription_id(raw)
      presentment = map_or_empty(raw["presentment_details"])
      status = to_string(raw["status"] || "draft")

      attrs = %{
        account_id: customer.account_id,
        customer_id: customer.id,
        subscription_id: subscription_id,
        provider: "stripe",
        provider_invoice_id: provider_invoice_id,
        livemode: livemode_flag(raw["livemode"], customer.livemode),
        status: status,
        currency: to_string(raw["currency"] || customer.currency || "usd"),
        amount_due: integer_or_zero(raw["amount_due"]),
        amount_paid: integer_or_zero(raw["amount_paid"]),
        presentment_currency: presentment["presentment_currency"],
        presentment_amount: presentment["presentment_amount"],
        hosted_invoice_url: raw["hosted_invoice_url"],
        invoice_pdf: raw["invoice_pdf"],
        collection_method: raw["collection_method"],
        attempt_count: integer_or_zero(raw["attempt_count"]),
        next_payment_attempt: unix_to_datetime(raw["next_payment_attempt"]),
        period_start: unix_to_datetime(raw["period_start"]),
        period_end: unix_to_datetime(raw["period_end"])
      }

      persist_invoice(provider_invoice_id, attrs, raw, customer.account_id, event_type, now, opts)
    end
  end

  defp persist_invoice(provider_invoice_id, attrs, raw, account_id, event_type, now, opts) do
    Repo.transact(fn ->
      existing =
        Repo.one(
          from i in Invoice,
            where: i.provider == "stripe" and i.provider_invoice_id == ^provider_invoice_id,
            lock: "FOR UPDATE"
        )

      attrs =
        attrs
        |> Map.put(
          :collection_method,
          attrs.collection_method || (existing && existing.collection_method)
        )
        |> Map.put(
          :payment_failed_at,
          resolve_payment_failed_at(attrs.status, event_type, existing, now)
        )

      with {:ok, invoice} <- upsert_invoice(existing, attrs) do
        maybe_notify_payment_failed(event_type, account_id, invoice, raw, opts)
        {:ok, invoice}
      end
    end)
  end

  defp resolve_payment_failed_at(status, _event_type, _existing, _now)
       when status in ["paid", "void", "uncollectible"],
       do: nil

  defp resolve_payment_failed_at(_status, "v1.invoice.payment_failed", existing, now) do
    (existing && existing.payment_failed_at) || now
  end

  defp resolve_payment_failed_at(_status, _event_type, existing, _now) do
    existing && existing.payment_failed_at
  end

  defp maybe_notify_payment_failed("v1.invoice.payment_failed", account_id, invoice, raw, opts) do
    unpaid? =
      invoice.status != "paid" and raw["paid"] != true and
        (invoice.amount_due == 0 or invoice.amount_paid < invoice.amount_due)

    if unpaid? do
      notify_payment_failed(account_id, invoice, opts)
    else
      :ok
    end
  end

  defp maybe_notify_payment_failed(_event_type, _account_id, _invoice, _raw, _opts), do: :ok

  @doc """
  Refetches the customer, subscriptions, and recent invoices for `account_id`
  directly from Stripe and mirrors them under the account's advisory lock.
  """
  @spec resync_account(String.t(), keyword()) ::
          {:ok,
           %{customer: Customer.t(), subscriptions: [Subscription.t()], invoices: [Invoice.t()]}}
          | {:error, :permanent, term()}
          | {:error, term()}
  def resync_account(account_id, opts \\ []) when is_binary(account_id) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)

    case Payments.customer_for_account(account_id) do
      nil ->
        {:error, :no_customer}

      %Customer{provider_customer_id: cus_id} ->
        with_account_lock(account_id, opts, fn ->
          do_resync_account(account_id, cus_id, provider, opts)
        end)
    end
  end

  @doc """
  Sweeps `:past_due` subscriptions whose grace window has elapsed and updates
  their `AccountProfiles` assignments to the configured free plan (or clears
  them when `free_plan` is `nil`).
  """
  @spec sweep_expired_past_due(keyword()) ::
          {:ok, %{checked: non_neg_integer(), downgraded: non_neg_integer()}}
  def sweep_expired_past_due(opts \\ []) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    grace_days = Keyword.get(config, :past_due_grace_days, 7)
    cutoff = DateTime.add(now, -grace_days * 86_400, :second)

    expired =
      Repo.all(
        from s in Subscription,
          where:
            s.status == :past_due and
              not is_nil(s.past_due_since) and
              s.past_due_since <= ^cutoff
      )

    downgraded =
      Enum.reduce(expired, 0, fn sub, count ->
        case sweep_one_expired_past_due(sub, config, now, opts) do
          :downgraded -> count + 1
          _ -> count
        end
      end)

    {:ok, %{checked: length(expired), downgraded: downgraded}}
  end

  defp sweep_one_expired_past_due(sub, config, now, opts) do
    with_account_lock(sub.account_id, opts, fn ->
      Repo.transact(fn -> downgrade_if_past_due_expired(sub.id, config, now) end)
    end)
    |> case do
      {:ok, :downgraded} -> :downgraded
      _ -> :skipped
    end
  end

  defp downgrade_if_past_due_expired(sub_id, config, now) do
    grace_days = Keyword.get(config, :past_due_grace_days, 7)

    case Repo.get(Subscription, sub_id) do
      %Subscription{status: :past_due} = current ->
        apply_past_due_sweep(current, config, now, grace_days)

      _ ->
        {:ok, :changed}
    end
  end

  defp apply_past_due_sweep(current, config, now, grace_days) do
    if Status.access?(current, now, past_due_grace_days: grace_days) do
      {:ok, :still_in_grace}
    else
      with :ok <- do_sync_account_profile(current, config, now), do: {:ok, :downgraded}
    end
  end

  defp do_resync_account(account_id, cus_id, provider, opts) do
    sync_opts = Keyword.merge(opts, account_id: account_id, lock: false)

    with {:ok, raw_customer} <- provider.fetch_resource("/v1/customers/#{cus_id}", []),
         {:ok, customer} <- sync_customer(raw_customer, sync_opts),
         {:ok, %{"data" => raw_subs}} <-
           provider.fetch_resource("/v1/subscriptions?customer=#{cus_id}&status=all&limit=10", []),
         ordered_subs = sort_subs_non_live_first(raw_subs),
         {:ok, subs} <- sync_list(ordered_subs, &sync_subscription(&1, sync_opts)),
         {:ok, %{"data" => raw_invoices}} <-
           provider.fetch_resource("/v1/invoices?customer=#{cus_id}&limit=20", []),
         {:ok, invoices} <- sync_list(raw_invoices, &sync_invoice(&1, sync_opts)) do
      {:ok, %{customer: customer, subscriptions: subs, invoices: invoices}}
    end
  end

  defp sort_subs_non_live_first(raw_subs) when is_list(raw_subs) do
    Enum.sort_by(raw_subs, fn raw ->
      status =
        Status.normalize(
          to_string(raw["status"] || "incomplete"),
          raw["cancel_at_period_end"] == true
        )

      if status in [:ended, :incomplete], do: 0, else: 1
    end)
  end

  defp sync_list(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, record} -> {:cont, {:ok, [record | acc]}}
        {:error, _} = err -> {:halt, err}
        {:error, :permanent, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp do_sync_subscription(customer, raw, {plan_key, items_attrs}, event_id, config, now, opts) do
    Repo.transact(fn ->
      existing =
        Repo.one(
          from s in Subscription,
            where: s.provider == "stripe" and s.provider_subscription_id == ^raw["id"],
            lock: "FOR UPDATE"
        )

      previous_status = existing && existing.status

      attrs =
        build_subscription_attrs(
          customer,
          raw,
          plan_key,
          items_attrs,
          existing,
          %{event_id: event_id, now: now}
        )

      with {:ok, sub} <- upsert_subscription(existing, attrs),
           :ok <- sync_subscription_items(sub, items_attrs),
           :ok <- maybe_clear_open_checkout(sub),
           :ok <- sync_account_profile(sub, config, now, opts) do
        loaded = Repo.preload(sub, :items, force: true)
        record_subscription_effects(loaded, previous_status, config, opts)
        maybe_enqueue_seat_reconciliation(loaded, config)
        {:ok, loaded}
      end
    end)
    |> unwrap_transaction_error()
  end

  defp maybe_clear_open_checkout(%Subscription{status: status, account_id: account_id})
       when status not in [:ended, :incomplete] do
    clear_open_checkout(account_id)
  end

  defp maybe_clear_open_checkout(_sub), do: :ok

  defp maybe_enqueue_seat_reconciliation(%Subscription{status: status} = sub, config)
       when status not in [:ended, :incomplete] do
    with plan_key when is_binary(plan_key) <- sub.plan_key,
         {:ok, %{seats: :auto}} <- Catalog.fetch_plan(plan_key, config),
         %SubscriptionItem{quantity: mirrored_qty} <- Enum.find(sub.items, &(&1.role == :seat)) do
      active_seats = Seats.count_active_seats(sub.account_id)

      if active_seats != mirrored_qty do
        _ = Seats.enqueue_sync(sub.account_id)
      end
    end

    :ok
  end

  defp maybe_enqueue_seat_reconciliation(_sub, _config), do: :ok

  defp build_subscription_attrs(customer, raw, plan_key, items_attrs, existing, %{
         event_id: event_id,
         now: now
       }) do
    raw_status = to_string(raw["status"] || "incomplete")
    cancel_at_period_end = raw["cancel_at_period_end"] == true
    normalized_status = Status.normalize(raw_status, cancel_at_period_end)
    {period_start, period_end} = compute_period_bounds(raw, items_attrs)
    presentment = map_or_empty(raw["presentment_details"])

    %{
      account_id: customer.account_id,
      customer_id: customer.id,
      provider: "stripe",
      provider_subscription_id: raw["id"],
      livemode: livemode_flag(raw["livemode"], customer.livemode),
      plan_key: field_or(plan_key, existing, :plan_key),
      status: normalized_status,
      provider_status: raw_status,
      currency: field_or(raw["currency"], existing, :currency) || customer.currency,
      presentment_currency: presentment["presentment_currency"],
      current_period_start: period_start,
      current_period_end: period_end,
      cancel_at_period_end: cancel_at_period_end,
      trial_start: unix_to_datetime(raw["trial_start"]),
      trial_end: unix_to_datetime(raw["trial_end"]),
      pause_collection: map_or_nil(raw["pause_collection"]),
      latest_invoice_id: extract_id(raw["latest_invoice"]),
      past_due_since: resolve_past_due_since(normalized_status, existing, now),
      last_event_id: field_or(event_id, existing, :last_event_id),
      synced_at: now
    }
  end

  defp resolve_past_due_since(
         :past_due,
         %Subscription{status: :past_due, past_due_since: since},
         _now
       )
       when not is_nil(since),
       do: since

  defp resolve_past_due_since(:past_due, _existing, now), do: now
  defp resolve_past_due_since(_status, _existing, _now), do: nil

  defp sync_subscription_items(sub, items_attrs) do
    incoming_ids = Enum.map(items_attrs, & &1.provider_item_id)

    from(i in SubscriptionItem,
      where: i.subscription_id == ^sub.id and i.provider_item_id not in ^incoming_ids
    )
    |> Repo.delete_all()

    Enum.reduce_while(items_attrs, :ok, fn item_attrs, :ok ->
      existing = Repo.get_by(SubscriptionItem, provider_item_id: item_attrs.provider_item_id)
      full_attrs = Map.put(item_attrs, :subscription_id, sub.id)

      result =
        case existing do
          nil -> %SubscriptionItem{} |> SubscriptionItem.changeset(full_attrs) |> Repo.insert()
          record -> record |> SubscriptionItem.changeset(full_attrs) |> Repo.update()
        end

      case result do
        {:ok, _} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  defp sync_account_profile(sub, config, now, opts) do
    if Keyword.get(opts, :sync_profile, true) do
      do_sync_account_profile(sub, config, now)
    else
      :ok
    end
  end

  defp do_sync_account_profile(sub, config, now) do
    effective_sub = Payments.live_subscription(sub.account_id) || sub
    assign_opts = build_profile_assign_opts(effective_sub)

    has_access? =
      Status.access?(effective_sub, now,
        past_due_grace_days: Keyword.get(config, :past_due_grace_days, 7)
      )

    apply_account_profile(has_access?, effective_sub, config, assign_opts)
  end

  defp build_profile_assign_opts(sub) do
    metadata =
      %{
        "provider_subscription_id" => sub.provider_subscription_id,
        "status" => Atom.to_string(sub.status)
      }
      |> maybe_put_plan_key(sub.plan_key)

    [
      actor: {:system, "payments"},
      reason: "stripe subscription #{sub.provider_subscription_id} #{sub.status}",
      metadata: metadata
    ]
  end

  defp maybe_put_plan_key(metadata, plan_key) when is_binary(plan_key),
    do: Map.put(metadata, "plan_key", plan_key)

  defp maybe_put_plan_key(metadata, _plan_key), do: metadata

  defp apply_account_profile(true, %Subscription{plan_key: plan_key} = sub, config, assign_opts)
       when is_binary(plan_key) do
    case Catalog.fetch_plan(plan_key, config) do
      {:ok, plan} -> assign_profile(sub.account_id, plan.profile, assign_opts)
      :error -> :ok
    end
  end

  defp apply_account_profile(true, _sub, _config, _assign_opts), do: :ok

  defp apply_account_profile(false, sub, config, assign_opts) do
    fallback_account_profile(sub.account_id, Catalog.free_plan(config), assign_opts)
  end

  defp fallback_account_profile(account_id, %{profile: free_profile}, assign_opts) do
    assign_profile(account_id, free_profile, assign_opts)
  end

  defp fallback_account_profile(account_id, nil, assign_opts) do
    case AccountProfiles.clear_system_assignment(account_id, assign_opts) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:permanent, reason}}
    end
  end

  defp assign_profile(account_id, profile_key, assign_opts) do
    case AccountProfiles.assign_system(account_id, profile_key, assign_opts) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error, {:permanent, {:profile_assignment_failed, profile_key, reason}}}
    end
  end

  defp record_subscription_effects(sub, previous_status, config, opts) do
    actor = actor_for(sub.account_id, opts)

    Audit.subscription_synced(actor, sub.id, %{
      provider_subscription_id: sub.provider_subscription_id,
      plan_key: sub.plan_key,
      status: sub.status,
      provider_status: sub.provider_status
    })

    if sub.status == :ended and previous_status != :ended and
         is_nil(Payments.live_subscription(sub.account_id)) do
      Audit.subscription_ended(actor, sub.id, %{
        provider_subscription_id: sub.provider_subscription_id,
        plan_key: sub.plan_key
      })

      plan_name =
        case sub.plan_key && Catalog.fetch_plan(sub.plan_key, config) do
          {:ok, plan} -> plan.name
          _ -> sub.plan_key || "paid"
        end

      if notifications_registered?() do
        Notifications.notify_account(
          sub.account_id,
          "payments:subscription_ended",
          %{"plan_name" => plan_name},
          subject: {"payments_subscription", sub.id},
          dedupe_key: "payments:subscription_ended:#{sub.provider_subscription_id}"
        )
      end
    end
  end

  defp notify_payment_failed(account_id, invoice, opts) do
    Audit.invoice_payment_failed(actor_for(account_id, opts), invoice.id, %{
      provider_invoice_id: invoice.provider_invoice_id,
      amount_due: invoice.amount_due,
      currency: invoice.currency,
      attempt_count: invoice.attempt_count
    })

    if notifications_registered?() do
      Notifications.notify_account(
        account_id,
        "payments:payment_failed",
        %{
          "amount_formatted" => Money.format(invoice.amount_due, invoice.currency),
          "invoice_url" => invoice.hosted_invoice_url
        },
        subject: {"payments_invoice", invoice.id},
        dedupe_key:
          "payments:payment_failed:#{invoice.provider_invoice_id}:#{invoice.attempt_count}"
      )
    end
  end

  defp notifications_registered? do
    case GoodBase.Notifications.Catalog.fetch("payments:payment_failed") do
      {:ok, _} -> true
      :error -> false
    end
  end

  defp ensure_mirrored_customer(raw, opts) do
    customer_field = raw["customer"]
    provider_customer_id = extract_id(customer_field)

    cond do
      is_nil(provider_customer_id) ->
        {:error, :permanent, :missing_customer}

      is_map(customer_field) ->
        sync_customer(customer_field, opts)

      true ->
        case Repo.get_by(Customer, provider: "stripe", provider_customer_id: provider_customer_id) do
          %Customer{} = existing ->
            {:ok, existing}

          nil ->
            sync_customer(
              %{
                "id" => provider_customer_id,
                "livemode" => raw["livemode"] == true,
                "metadata" => raw["metadata"] || %{},
                "currency" => raw["currency"]
              },
              opts
            )
        end
    end
  end

  defp resolve_account_id(raw, existing, opts) do
    candidate =
      Keyword.get(opts, :account_id) ||
        get_in(raw, ["metadata", "account_id"]) ||
        (existing && existing.account_id)

    with id when is_binary(id) <- candidate,
         {:ok, uuid} <- Ecto.UUID.cast(id),
         true <- Repo.exists?(from a in Accounts.Account, where: a.id == ^uuid) do
      {:ok, uuid}
    else
      _ -> {:error, {:permanent, :unknown_account}}
    end
  end

  defp resolve_items_and_plan(raw, config) do
    index = Catalog.lookup_key_index(config)
    raw_items = get_in(raw, ["items", "data"]) || []

    resolved =
      Enum.map(raw_items, fn item ->
        price = map_or_empty(item["price"])
        price_id = price["id"] || ""
        lookup_key = price["lookup_key"] || lookup_key_from_cache(price_id)
        entry = lookup_key && Map.get(index, lookup_key)

        {
          entry && entry.plan_key,
          %{
            provider_item_id: item["id"],
            provider_price_id: price_id,
            role: (entry && entry.role) || :base,
            quantity: integer_or_default(item["quantity"], 1),
            current_period_start: unix_to_datetime(item["current_period_start"]),
            current_period_end: unix_to_datetime(item["current_period_end"])
          }
        }
      end)

    plan_key =
      Enum.find_value(resolved, fn {key, _} -> key end) ||
        get_in(raw, ["metadata", "plan_key"])

    {:ok, {plan_key, Enum.map(resolved, &elem(&1, 1))}}
  end

  defp lookup_key_from_cache(""), do: nil

  defp lookup_key_from_cache(price_id) do
    case PriceCache.fetch_by_id(price_id) do
      {:ok, %{lookup_key: key}} -> key
      :error -> nil
    end
  end

  defp compute_period_bounds(raw, items_attrs) do
    item_starts = items_attrs |> Enum.map(& &1.current_period_start) |> Enum.reject(&is_nil/1)
    item_ends = items_attrs |> Enum.map(& &1.current_period_end) |> Enum.reject(&is_nil/1)

    start_dt =
      case item_starts do
        [] -> unix_to_datetime(raw["current_period_start"])
        list -> Enum.min(list, DateTime)
      end

    end_dt =
      case item_ends do
        [] -> unix_to_datetime(raw["current_period_end"])
        list -> Enum.max(list, DateTime)
      end

    {start_dt, end_dt}
  end

  defp find_subscription_id(raw) do
    sub_id =
      extract_id(raw["subscription"]) ||
        get_in(raw, ["parent", "subscription_details", "subscription"])

    if is_binary(sub_id) do
      case Repo.get_by(Subscription, provider: "stripe", provider_subscription_id: sub_id) do
        %Subscription{id: id} -> id
        nil -> nil
      end
    end
  end

  defp upsert_customer(nil, attrs) do
    case %Customer{} |> Customer.changeset(attrs) |> Repo.insert() do
      {:ok, customer} -> {:ok, customer, true}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp upsert_customer(%Customer{} = existing, attrs) do
    case existing |> Customer.changeset(attrs) |> Repo.update() do
      {:ok, customer} -> {:ok, customer, false}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp upsert_subscription(nil, attrs),
    do: %Subscription{} |> Subscription.changeset(attrs) |> Repo.insert()

  defp upsert_subscription(%Subscription{} = existing, attrs),
    do: existing |> Subscription.changeset(attrs) |> Repo.update()

  defp upsert_invoice(nil, attrs), do: %Invoice{} |> Invoice.changeset(attrs) |> Repo.insert()

  defp upsert_invoice(%Invoice{} = existing, attrs),
    do: existing |> Invoice.changeset(attrs) |> Repo.update()

  defp unwrap_transaction_error({:error, {:permanent, reason}}), do: {:error, :permanent, reason}
  defp unwrap_transaction_error(other), do: other

  defp actor_for(account_id, opts) do
    Keyword.get_lazy(opts, :actor, fn -> Audit.stripe_actor(account_id) end)
  end

  defp extract_id(%{"id" => id}) when is_binary(id), do: id
  defp extract_id(id) when is_binary(id) and id != "", do: id
  defp extract_id(_), do: nil

  defp map_or_empty(value) when is_map(value), do: value
  defp map_or_empty(_), do: %{}

  defp map_or_nil(value) when is_map(value), do: value
  defp map_or_nil(_), do: nil

  defp field_or(nil, %{} = existing, field), do: Map.get(existing, field)
  defp field_or(value, _existing, _field), do: value

  defp integer_or_zero(value) when is_integer(value), do: value
  defp integer_or_zero(_), do: 0

  defp integer_or_default(value, _default) when is_integer(value) and value >= 0, do: value
  defp integer_or_default(_value, default), do: default

  defp unix_to_datetime(ts) when is_integer(ts) and ts > 0 do
    case DateTime.from_unix(ts) do
      {:ok, dt} -> dt
      _ -> nil
    end
  end

  defp unix_to_datetime(_), do: nil

  defp livemode_flag(value, _fallback) when is_boolean(value), do: value
  defp livemode_flag(_value, fallback) when is_boolean(fallback), do: fallback
  defp livemode_flag(_value, _fallback), do: false
end
