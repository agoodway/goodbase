defmodule GoodBase.Payments.UsageReporter do
  @moduledoc """
  Reports committed `GoodBase.Usage` deltas to Stripe Billing Meters via
  `POST /v2/billing/meter_events`.

  Acquires a per-account Postgres advisory lock (`payments:sync:usage:<id>`) to
  prevent concurrent writes to the same Stripe customer/meter (`409`), reports
  only committed `current` usage (never pending `reserved` units), sends
  deterministic identifiers (`account:key:period:new_total`), and treats Stripe's
  `400 duplicate_meter_event` as idempotent success.
  """

  import Ecto.Query

  require Logger

  alias GoodBase.Payments

  alias GoodBase.Payments.{
    Audit,
    Catalog,
    PriceCache,
    Subscription,
    SubscriptionItem,
    Sync,
    UsageReport
  }

  alias GoodBase.{Repo, Usage}

  @type flush_result :: %{
          reported: non_neg_integer(),
          skipped: non_neg_integer(),
          errors: non_neg_integer()
        }

  @doc """
  Flushes committed usage deltas for every metered key on `account_id`'s live
  subscription.

  Options:
  - `:now` — `%DateTime{}` override (default `DateTime.utc_now/0`)
  - `:config` — catalog config override
  - `:provider` — `GoodBase.Payments.Provider` module override
  - `:usage_status_fun` — 3-arity override for `GoodBase.Usage.status/3` in tests
  - `:lock` — set `false` when caller already holds the lock or inside single-conn tests
  """
  @spec flush_account(String.t(), keyword()) :: {:ok, flush_result()} | {:error, term()}
  def flush_account(account_id, opts \\ []) when is_binary(account_id) do
    Sync.with_sync_lock("usage:" <> account_id, opts, fn ->
      do_flush_account(account_id, opts)
    end)
  end

  @doc """
  Flushes committed usage deltas across every account with a live metered
  subscription.
  """
  @spec flush_all(keyword()) ::
          {:ok,
           %{
             accounts: non_neg_integer(),
             reported: non_neg_integer(),
             skipped: non_neg_integer(),
             errors: non_neg_integer()
           }}
  def flush_all(opts \\ []) do
    account_ids = metered_account_ids()

    totals =
      Enum.reduce(account_ids, %{accounts: 0, reported: 0, skipped: 0, errors: 0}, fn id, acc ->
        case flush_account(id, opts) do
          {:ok, %{reported: r, skipped: s, errors: e}} ->
            %{
              accounts: acc.accounts + 1,
              reported: acc.reported + r,
              skipped: acc.skipped + s,
              errors: acc.errors + e
            }

          {:error, reason} ->
            Logger.warning("GoodBase.Payments.UsageReporter failed for #{id}: #{inspect(reason)}")
            %{acc | accounts: acc.accounts + 1, errors: acc.errors + 1}
        end
      end)

    {:ok, totals}
  end

  defp do_flush_account(account_id, opts) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)

    with %{plan_key: plan_key} = sub when is_binary(plan_key) <-
           Payments.live_subscription(account_id),
         %{provider_customer_id: cus_id} <- Payments.customer_for_account(account_id),
         {:ok, plan} <- Catalog.fetch_plan(plan_key, config),
         meters when map_size(meters) > 0 <- metered_map_for_subscription(plan, sub, config) do
      ctx = %{
        account_id: account_id,
        customer_id: cus_id,
        now: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0),
        provider: Keyword.get_lazy(opts, :provider, &Payments.provider/0),
        usage_status_fun: Keyword.get(opts, :usage_status_fun, &Usage.status/3),
        req_opts:
          Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options, :context])
      }

      flush_meters(meters, ctx)
    else
      _ -> {:ok, %{reported: 0, skipped: 0, errors: 0}}
    end
  end

  defp flush_meters(meters, ctx) do
    Enum.reduce_while(meters, {:ok, %{reported: 0, skipped: 0, errors: 0}}, fn {usage_key,
                                                                                event_name},
                                                                               {:ok, acc} ->
      case flush_meter(usage_key, event_name, ctx) do
        {:ok, :reported} -> {:cont, {:ok, %{acc | reported: acc.reported + 1}}}
        {:ok, :skipped} -> {:cont, {:ok, %{acc | skipped: acc.skipped + 1}}}
        {:error, :permanent, _reason} -> {:cont, {:ok, %{acc | errors: acc.errors + 1}}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp flush_meter(usage_key, event_name, ctx) do
    case ctx.usage_status_fun.(ctx.account_id, usage_key, ctx.now) do
      {:ok, %{current: current, period: %DateTime{} = period} = status}
      when is_integer(current) and current >= 0 ->
        flush_meter_windows(usage_key, event_name, current, period, status[:reset], ctx)

      {:error, reason} ->
        Logger.warning(
          "GoodBase.Payments.UsageReporter skipped #{usage_key} for #{ctx.account_id}: #{inspect(reason)}"
        )

        {:ok, :skipped}
    end
  end

  defp flush_meter_windows(usage_key, event_name, current, period, reset, ctx) do
    with {:ok, prev_outcome} <-
           maybe_flush_previous_window(usage_key, event_name, period, ctx),
         {:ok, curr_outcome} <-
           flush_window(usage_key, event_name, current, period, reset, ctx.now, ctx) do
      if prev_outcome == :reported or curr_outcome == :reported,
        do: {:ok, :reported},
        else: {:ok, :skipped}
    end
  end

  defp maybe_flush_previous_window(usage_key, event_name, current_period, ctx) do
    prev_now = DateTime.add(current_period, -1, :second)

    case ctx.usage_status_fun.(ctx.account_id, usage_key, prev_now) do
      {:ok, %{current: prev_current, period: %DateTime{} = prev_period} = prev_status}
      when is_integer(prev_current) and prev_current >= 0 and prev_period != current_period ->
        flush_window(
          usage_key,
          event_name,
          prev_current,
          prev_period,
          prev_status[:reset] || current_period,
          prev_now,
          ctx
        )

      _ ->
        {:ok, :skipped}
    end
  end

  defp flush_window(usage_key, event_name, current, period, reset, event_now, ctx) do
    case claim_pending_attempt(ctx.account_id, usage_key, period, current, reset, event_now) do
      {:ok, :skipped} ->
        {:ok, :skipped}

      {:ok, %UsageReport{} = report} ->
        deliver_pending_attempt(
          report,
          usage_key,
          event_name,
          current,
          period,
          reset,
          event_now,
          ctx
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp claim_pending_attempt(account_id, usage_key, period, current, reset, event_now) do
    Repo.transact(fn ->
      report = lock_or_create_report!(account_id, usage_key, period)

      cond do
        is_integer(report.pending_delta) and report.pending_delta > 0 and
            is_binary(report.pending_identifier) ->
          {:ok, report}

        current > report.reported_units ->
          delta = current - report.reported_units
          target_total = report.reported_units + delta
          identifier = "#{account_id}:#{usage_key}:#{DateTime.to_iso8601(period)}:#{target_total}"
          event_ts = clamp_timestamp(event_now, period, reset)

          report
          |> UsageReport.changeset(%{
            pending_delta: delta,
            pending_identifier: identifier,
            pending_timestamp: event_ts
          })
          |> Repo.update()

        true ->
          {:ok, :skipped}
      end
    end)
  end

  defp lock_or_create_report!(account_id, usage_key, period) do
    _ =
      %UsageReport{}
      |> UsageReport.changeset(%{
        account_id: account_id,
        usage_key: usage_key,
        period: period,
        reported_units: 0
      })
      |> Repo.insert(
        on_conflict: :nothing,
        conflict_target: [:account_id, :usage_key, :period]
      )

    Repo.one!(
      from r in UsageReport,
        where:
          r.account_id == ^account_id and
            r.usage_key == ^usage_key and
            r.period == ^period,
        lock: "FOR UPDATE"
    )
  end

  defp deliver_pending_attempt(
         %UsageReport{
           pending_delta: delta,
           pending_identifier: identifier,
           pending_timestamp: event_ts
         } = report,
         usage_key,
         event_name,
         current,
         period,
         reset,
         event_now,
         ctx
       ) do
    ts = event_ts || clamp_timestamp(event_now, period, reset)

    params = %{
      event_name: event_name,
      identifier: identifier,
      timestamp: DateTime.to_iso8601(ts),
      payload: %{
        stripe_customer_id: ctx.customer_id,
        value: Integer.to_string(delta)
      }
    }

    req_opts = Keyword.put(ctx.req_opts, :idempotency_key, identifier)

    case ctx.provider.record_meter_event(params, req_opts) do
      {:ok, _resp} ->
        commit_and_maybe_continue(
          report,
          usage_key,
          event_name,
          current,
          period,
          reset,
          event_now,
          ctx
        )

      {:error, err} ->
        window = %{
          usage_key: usage_key,
          event_name: event_name,
          current: current,
          period: period,
          reset: reset,
          event_now: event_now
        }

        handle_meter_error(err, report, window, ctx)
    end
  end

  defp handle_meter_error(err, report, window, ctx) do
    cond do
      duplicate_meter_event?(err) ->
        commit_and_maybe_continue(
          report,
          window.usage_key,
          window.event_name,
          window.current,
          window.period,
          window.reset,
          window.event_now,
          ctx
        )

      transient_meter_error?(err) ->
        {:error, err}

      true ->
        _ = clear_pending_attempt(report.id)

        Logger.warning(
          "GoodBase.Payments.UsageReporter permanent error for #{ctx.account_id}/#{window.usage_key}: #{inspect(err)}"
        )

        {:error, :permanent, err}
    end
  end

  defp commit_and_maybe_continue(
         report,
         usage_key,
         event_name,
         current,
         period,
         reset,
         event_now,
         ctx
       ) do
    with {:ok, updated} <- commit_pending_attempt(report) do
      if current > updated.reported_units do
        flush_window(usage_key, event_name, current, period, reset, event_now, ctx)
      else
        {:ok, :reported}
      end
    end
  end

  defp commit_pending_attempt(%UsageReport{} = report) do
    Repo.transact(fn ->
      locked =
        Repo.one!(
          from r in UsageReport,
            where: r.id == ^report.id,
            lock: "FOR UPDATE"
        )

      delta = locked.pending_delta || 0
      new_total = locked.reported_units + delta
      identifier = locked.pending_identifier

      with {:ok, updated} <-
             locked
             |> UsageReport.changeset(%{
               reported_units: new_total,
               last_identifier: identifier,
               pending_delta: nil,
               pending_identifier: nil,
               pending_timestamp: nil
             })
             |> Repo.update() do
        Audit.usage_reported(Audit.stripe_actor(locked.account_id), updated.id, %{
          usage_key: locked.usage_key,
          period: DateTime.to_iso8601(locked.period),
          delta: delta,
          reported_units: new_total,
          identifier: identifier
        })

        {:ok, updated}
      end
    end)
  end

  defp clear_pending_attempt(report_id) do
    Repo.update_all(
      from(r in UsageReport, where: r.id == ^report_id),
      set: [pending_delta: nil, pending_identifier: nil, pending_timestamp: nil]
    )
  end

  defp metered_map_for_subscription(plan, sub, config) do
    metered_items = Enum.filter(sub.items || [], &(&1.role == :metered))

    if metered_items == [] do
      %{}
    else
      resolved = resolve_metered_items(metered_items, Catalog.lookup_key_index(config))
      if map_size(resolved) > 0, do: resolved, else: fallback_metered_map(plan, sub)
    end
  end

  defp resolve_metered_items(metered_items, index) do
    Enum.reduce(metered_items, %{}, fn item, acc ->
      case resolve_metered_item(item, index) do
        {usage_key, lookup_key} -> Map.put(acc, usage_key, lookup_key)
        nil -> acc
      end
    end)
  end

  defp resolve_metered_item(%{provider_price_id: price_id}, index)
       when is_binary(price_id) and price_id != "" do
    with {:ok, %{lookup_key: lookup_key}} <- PriceCache.fetch_by_id(price_id),
         %{role: :metered, usage_key: usage_key} when is_binary(usage_key) <-
           Map.get(index, lookup_key) do
      {usage_key, lookup_key}
    else
      _ -> nil
    end
  end

  defp resolve_metered_item(_item, _index), do: nil

  defp fallback_metered_map(plan, sub) do
    if annual_subscription?(sub) and plan.annual do
      plan.annual.metered
    else
      plan.prices.metered
    end
  end

  defp annual_subscription?(%{items: items}) when is_list(items) do
    Enum.any?(items, fn item ->
      case item.provider_price_id && PriceCache.fetch_by_id(item.provider_price_id) do
        {:ok, %{interval: "year"}} -> true
        _ -> false
      end
    end)
  end

  defp annual_subscription?(_sub), do: false

  defp metered_account_ids do
    from(s in Subscription,
      join: i in SubscriptionItem,
      on: i.subscription_id == s.id,
      where: s.status not in [:ended, :incomplete] and i.role == :metered,
      distinct: true,
      select: s.account_id
    )
    |> Repo.all()
  end

  defp clamp_timestamp(now, period, %DateTime{} = reset) do
    latest = DateTime.add(reset, -1, :second)

    cond do
      DateTime.compare(now, period) == :lt -> period
      DateTime.compare(now, latest) == :gt -> latest
      true -> now
    end
  end

  defp clamp_timestamp(now, period, _reset) do
    if DateTime.compare(now, period) == :lt, do: period, else: now
  end

  defp duplicate_meter_event?(%{status: 400, code: "duplicate_meter_event"}), do: true

  defp duplicate_meter_event?(%{status: 400, message: msg}) when is_binary(msg) do
    String.contains?(msg, "duplicate_meter_event") or
      String.contains?(String.downcase(msg), "already been received")
  end

  defp duplicate_meter_event?(_), do: false

  defp transient_meter_error?(%{status: 409}), do: true
  defp transient_meter_error?(%{transient?: true}), do: true
  defp transient_meter_error?(_), do: false
end
