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
  alias GoodBase.Payments.{Audit, Catalog, Subscription, SubscriptionItem, Sync, UsageReport}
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
         meters when map_size(meters) > 0 <- metered_map_for_subscription(plan, sub) do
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
        report_delta(usage_key, event_name, current, period, status[:reset], ctx)

      {:error, reason} ->
        Logger.warning(
          "GoodBase.Payments.UsageReporter skipped #{usage_key} for #{ctx.account_id}: #{inspect(reason)}"
        )

        {:ok, :skipped}
    end
  end

  defp report_delta(usage_key, event_name, current, period, reset, ctx) do
    existing =
      Repo.get_by(UsageReport, account_id: ctx.account_id, usage_key: usage_key, period: period)

    reported = if existing, do: existing.reported_units, else: 0
    delta = current - reported

    if delta <= 0 do
      {:ok, :skipped}
    else
      send_meter_event(existing, usage_key, event_name, current, delta, period, reset, ctx)
    end
  end

  defp send_meter_event(existing, usage_key, event_name, current, delta, period, reset, ctx) do
    identifier = "#{ctx.account_id}:#{usage_key}:#{DateTime.to_iso8601(period)}:#{current}"
    event_ts = clamp_timestamp(ctx.now, period, reset)

    params = %{
      event_name: event_name,
      identifier: identifier,
      timestamp: DateTime.to_iso8601(event_ts),
      payload: %{
        stripe_customer_id: ctx.customer_id,
        value: Integer.to_string(delta)
      }
    }

    req_opts = Keyword.put(ctx.req_opts, :idempotency_key, identifier)

    case ctx.provider.record_meter_event(params, req_opts) do
      {:ok, _resp} ->
        persist_watermark(existing, ctx.account_id, usage_key, period, current, delta, identifier)

      {:error, err} ->
        handle_meter_error(
          err,
          existing,
          ctx.account_id,
          usage_key,
          period,
          current,
          delta,
          identifier
        )
    end
  end

  defp handle_meter_error(
         err,
         existing,
         account_id,
         usage_key,
         period,
         current,
         delta,
         identifier
       ) do
    cond do
      duplicate_meter_event?(err) ->
        persist_watermark(existing, account_id, usage_key, period, current, delta, identifier)

      transient_meter_error?(err) ->
        {:error, err}

      true ->
        Logger.warning(
          "GoodBase.Payments.UsageReporter permanent error for #{account_id}/#{usage_key}: #{inspect(err)}"
        )

        {:error, :permanent, err}
    end
  end

  defp persist_watermark(existing, account_id, usage_key, period, current, delta, identifier) do
    attrs = %{
      account_id: account_id,
      usage_key: usage_key,
      period: period,
      reported_units: current,
      last_identifier: identifier
    }

    Repo.transact(fn ->
      result =
        case existing do
          nil -> %UsageReport{} |> UsageReport.changeset(attrs) |> Repo.insert()
          record -> record |> UsageReport.changeset(attrs) |> Repo.update()
        end

      with {:ok, report} <- result do
        Audit.usage_reported(Audit.stripe_actor(account_id), report.id, %{
          usage_key: usage_key,
          period: DateTime.to_iso8601(period),
          delta: delta,
          reported_units: current,
          identifier: identifier
        })

        {:ok, :reported}
      end
    end)
  end

  defp metered_map_for_subscription(plan, sub) do
    has_metered_item? = Enum.any?(sub.items || [], &(&1.role == :metered))

    if has_metered_item? do
      annual_metered = if plan.annual, do: plan.annual.metered, else: %{}
      Map.merge(annual_metered, plan.prices.metered)
    else
      %{}
    end
  end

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
