defmodule GoodBase.Payments.Stripe.Events.Subscription do
  @moduledoc """
  Handles Stripe v2 thin events for subscriptions (`v1.customer.subscription.*`).

  Refetches the subscription via `related_object.url` under an advisory lock and
  delegates to `GoodBase.Payments.Sync.sync_subscription/2`. For
  `v1.customer.subscription.trial_will_end`, confirms the refetched subscription
  is still `trialing` with a future `trial_end` before notifying members.
  """

  alias GoodBase.Payments
  alias GoodBase.Payments.{Catalog, Notifications, Sync}

  @handled_types [
    "v1.customer.subscription.created",
    "v1.customer.subscription.updated",
    "v1.customer.subscription.deleted",
    "v1.customer.subscription.paused",
    "v1.customer.subscription.resumed",
    "v1.customer.subscription.trial_will_end"
  ]

  @doc "Returns the Stripe thin event types handled by this module."
  @spec event_types() :: [String.t()]
  def event_types, do: @handled_types

  @doc "Processes a thin `v1.customer.subscription.*` event."
  @spec handle(map(), keyword()) ::
          :ok | :ignore | {:error, :permanent, term()} | {:error, term()}
  def handle(payload, opts \\ [])

  def handle(
        %{"type" => type, "related_object" => %{"id" => sub_id, "url" => url}} = payload,
        opts
      )
      when type in @handled_types and is_binary(sub_id) and is_binary(url) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)

    with {:ok, raw_sub} <- provider.fetch_resource(url, req_opts) do
      lock_key = Sync.lock_key_for_resource(raw_sub, "subscription:" <> sub_id)

      Sync.with_sync_lock(lock_key, opts, fn ->
        sync_and_notify(raw_sub, type, payload, opts)
      end)
    end
  end

  def handle(_payload, _opts), do: :ignore

  defp sync_and_notify(raw_sub, type, payload, opts) do
    with {:ok, sub} <-
           Sync.sync_subscription(
             raw_sub,
             Keyword.merge(opts, event_id: payload["id"], lock: false)
           ) do
      if type == "v1.customer.subscription.trial_will_end" do
        maybe_notify_trial_ending(sub, raw_sub, opts)
      end

      :ok
    end
  end

  defp maybe_notify_trial_ending(sub, raw_sub, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)

    if raw_sub["status"] == "trialing" and is_struct(sub.trial_end, DateTime) and
         DateTime.compare(sub.trial_end, now) == :gt and notifications_registered?() do
      plan_name =
        case sub.plan_key && Catalog.fetch_plan(sub.plan_key, config) do
          {:ok, plan} -> plan.name
          _ -> sub.plan_key || "subscription"
        end

      Notifications.notify_account(
        sub.account_id,
        "payments:trial_ending",
        %{
          "plan_name" => plan_name,
          "trial_end_date" => Date.to_iso8601(DateTime.to_date(sub.trial_end))
        },
        subject: {"payments_subscription", sub.id},
        dedupe_key:
          "payments:trial_ending:#{sub.provider_subscription_id}:#{DateTime.to_unix(sub.trial_end)}"
      )
    end
  end

  defp notifications_registered? do
    case GoodBase.Notifications.Catalog.fetch("payments:trial_ending") do
      {:ok, _} -> true
      :error -> false
    end
  end

  defp request_opts(payload, opts) do
    base = Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])

    case payload["context"] do
      ctx when is_binary(ctx) and ctx != "" -> Keyword.put(base, :context, ctx)
      _ -> base
    end
  end
end
