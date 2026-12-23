defmodule GoodBase.Payments.Seats do
  @moduledoc """
  Seat counting, invite/unlock capacity enforcement for `seats: :capped` plans,
  and Stripe subscription-item quantity synchronization for `seats: :auto` plans.

  A seat is an unlocked human membership (`GoodBase.Accounts.AccountUser` with
  `locked_at: nil`), including the Owner and excluding service accounts.
  """

  @behaviour GoodBase.Hooks.Observer

  alias GoodBase.Hooks.Event
  alias GoodBase.Payments
  alias GoodBase.Payments.{Audit, Catalog, Queries, SeatSyncJob, SubscriptionItem, Sync}
  alias GoodBase.Repo

  @doc "Returns the count of unlocked human memberships in `account_id`."
  @spec count_active_seats(String.t()) :: non_neg_integer()
  def count_active_seats(account_id) when is_binary(account_id) do
    Queries.count_active_seats(account_id)
  end

  @doc """
  Enforces purchased seat capacity before inviting or unlocking a member.

  Returns `{:error, :seat_limit_reached}` when the account has a live
  subscription on a `seats: :capped` plan and active seats have reached or
  exceeded the mirrored `:seat` item quantity. Returns `:ok` for `:auto` plans,
  plans without seat billing, or accounts without a live subscription.
  """
  @spec check_seat_capacity(String.t(), keyword()) :: :ok | {:error, :seat_limit_reached}
  def check_seat_capacity(account_id, opts \\ []) when is_binary(account_id) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)

    with %{plan_key: plan_key, items: items} when is_binary(plan_key) <-
           Payments.live_subscription(account_id),
         {:ok, %{seats: :capped}} <- Catalog.fetch_plan(plan_key, config),
         %SubscriptionItem{quantity: purchased} <- find_seat_item(items) do
      if count_active_seats(account_id) >= purchased do
        {:error, :seat_limit_reached}
      else
        :ok
      end
    else
      _ -> :ok
    end
  end

  @doc """
  Synchronizes the `:seat` subscription item quantity in Stripe to match the
  account's active unlocked membership count under a per-account advisory lock.

  Returns:
  - `{:ok, :noop}` when no live `:auto` seat subscription exists
  - `{:ok, :unchanged}` when Stripe already matches the active seat count
  - `{:ok, %{quantity: pos_integer(), item: SubscriptionItem.t()}}` after updating Stripe
  - `{:error, :sync_locked}` or provider errors for PgFlow retry
  """
  @spec sync_account(String.t(), keyword()) ::
          {:ok, :noop | :unchanged | %{quantity: pos_integer(), item: SubscriptionItem.t()}}
          | {:error, term()}
  def sync_account(account_id, opts \\ []) when is_binary(account_id) do
    Sync.with_sync_lock("seats:" <> account_id, opts, fn ->
      do_sync_account(account_id, opts)
    end)
  end

  @doc """
  Enqueues a `GoodBase.Payments.SeatSyncJob` for `account_id`.

  Accepts an optional `:enqueue_fun` override for unit tests; otherwise calls
  `PgFlow.enqueue/2` when the PgFlow worker supervisor is running.
  """
  @spec enqueue_sync(String.t(), keyword()) :: :ok | {:error, term()}
  def enqueue_sync(account_id, opts \\ []) when is_binary(account_id) do
    case Keyword.get(opts, :enqueue_fun) ||
           Application.get_env(:goodbase_payments, :seat_sync_enqueue_fun) do
      fun when is_function(fun, 1) ->
        normalize_enqueue(fun.(account_id))

      nil ->
        enqueue_pgflow(account_id)
    end
  end

  @impl GoodBase.Hooks.Observer
  @doc "Durable hook observer for `accounts.member.{invited,removed,locked,unlocked}`."
  def handle(%Event{account_id: account_id}, _target) when is_binary(account_id) do
    enqueue_sync(account_id)
  end

  def handle(_event, _target), do: :ok

  defp do_sync_account(account_id, opts) do
    config = Keyword.get_lazy(opts, :config, &Payments.config/0)
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)

    with %{plan_key: plan_key, items: items} = sub when is_binary(plan_key) <-
           Payments.live_subscription(account_id),
         {:ok, %{seats: :auto} = plan} <- Catalog.fetch_plan(plan_key, config),
         %SubscriptionItem{} = seat_item <- find_seat_item(items) do
      desired = max(count_active_seats(account_id), 1)

      if desired == seat_item.quantity do
        {:ok, :unchanged}
      else
        push_seat_quantity(provider, sub, seat_item, plan, desired, opts)
      end
    else
      _ -> {:ok, :noop}
    end
  end

  defp push_seat_quantity(provider, sub, seat_item, plan, desired, opts) do
    transition_stamp =
      case seat_item.updated_at do
        %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
        _ -> 0
      end

    req_opts =
      opts
      |> Keyword.take([:secret_key, :api_version, :base_url, :req_options])
      |> Keyword.put(
        :idempotency_key,
        "seat:#{sub.account_id}:#{sub.provider_subscription_id}:#{seat_item.quantity}-to-#{desired}:#{transition_stamp}"
      )

    params = %{
      quantity: desired,
      proration_behavior: plan.proration_behavior
    }

    with {:ok, _stripe_item} <-
           provider.update_subscription_item(seat_item.provider_item_id, params, req_opts),
         {:ok, updated_item} <- persist_seat_quantity(sub, seat_item, desired) do
      {:ok, %{quantity: desired, item: updated_item}}
    end
  end

  defp persist_seat_quantity(sub, seat_item, desired) do
    Repo.transact(fn ->
      with {:ok, updated} <-
             seat_item
             |> SubscriptionItem.changeset(%{quantity: desired})
             |> Repo.update() do
        Audit.seats_synced(Audit.stripe_actor(sub.account_id), sub.id, %{
          provider_subscription_id: sub.provider_subscription_id,
          provider_item_id: seat_item.provider_item_id,
          previous_quantity: seat_item.quantity,
          quantity: desired
        })

        {:ok, updated}
      end
    end)
  end

  defp find_seat_item(items) when is_list(items) do
    Enum.find(items, &(&1.role == :seat))
  end

  defp enqueue_pgflow(account_id) do
    if Process.whereis(PgFlow.WorkerSupervisor) do
      case PgFlow.enqueue(SeatSyncJob, %{"account_id" => account_id}) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp normalize_enqueue(:ok), do: :ok
  defp normalize_enqueue({:ok, _}), do: :ok
  defp normalize_enqueue({:error, _} = err), do: err
end
