defmodule GoodBase.Usage do
  @moduledoc """
  Account-scoped usage. Consumption and reservations share an event namespace
  across periods. Concurrent jobs hold a reservation until cancellation or
  lease expiry. Mutate live resources exclusively through mutate/3.
  """
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Usage.{Ledger, Receipt, Window}

  @lease_seconds 900

  @doc "Current policy and live balances. Expired leases never count against availability."
  def status(id, key, at) do
    with {:ok, p} <- Ledger.policy(id, key, at) do
      window = Ledger.read(p)
      current = Ledger.count(p, window)
      reserved = Ledger.reserved(window, at)
      remaining = if is_integer(p.limit), do: max(p.limit - current - reserved, 0), else: p.limit

      {:ok,
       %{
         current: current,
         reserved: reserved,
         remaining: remaining,
         limit: p.limit,
         period: p.period,
         reset: p.reset,
         mode: p.mode
       }}
    end
  end

  @doc "Newest recorded periods first, without event or account identifiers."
  def history(id, key, page, page_size) do
    Repo.all(
      from w in Window,
        where: w.account_id == ^id and w.key == ^key,
        order_by: [desc: w.period],
        offset: ^((page - 1) * page_size),
        limit: ^page_size,
        select: map(w, [:period, :current, :reserved])
    )
  end

  @doc "Count an independent API or MCP dispatch without storing an idempotency receipt."
  def dispatch(id, key, at \\ nil) when key in ["usage.api", "usage.mcp"] do
    with {:ok, policy} <- Ledger.policy(id, key, at || DateTime.utc_now()) do
      if policy.limit == "unlimited" or policy.mode == :monitor do
        Ledger.increment(policy)
      else
        limited_dispatch(id, key, at)
      end
    end
  end

  defp limited_dispatch(id, key, at) do
    Ledger.serialized(id, key, at, fn now ->
      charge(%{account_id: id, key: key, units: 1, kind: "dispatch"}, now)
    end)
  end

  @doc "Charge one event exactly once, even across calendar boundaries."
  def consume(id, key, units, event, at \\ nil), do: record(id, key, units, event, "consume", at)

  @doc "Hold capacity for up to fifteen minutes."
  def reserve(id, key, units, event, at \\ nil), do: record(id, key, units, event, "reserve", at)

  defp record(id, key, units, event, kind, at)
       when is_integer(units) and units > 0 and is_binary(event) and event != "" do
    Ledger.serialized(id, key, at, fn now ->
      case Repo.get_by(Receipt, account_id: id, key: key, event_id: event) do
        nil ->
          charge(
            %Receipt{account_id: id, key: key, event_id: event, kind: kind, units: units},
            now
          )

        %{kind: ^kind, units: ^units} = r ->
          {:ok, r}

        _ ->
          {:error, :event_conflict}
      end
    end)
  end

  defp record(_, _, _, _, _, _), do: {:error, :invalid_event}

  defp charge(r, now) do
    with {:ok, p} <- Ledger.policy(r.account_id, r.key, now) do
      w = Ledger.lock_window(p)

      cond do
        p.meter == :resource or (p.meter == :concurrent and r.kind == "consume") ->
          {:error, :invalid_meter}

        Ledger.blocked?(p, w.current + w.reserved + r.units) ->
          Ledger.event(p, "usage_blocked", w.current, w.current)
          {:error, :limit_exceeded}

        true ->
          persist(p, w, r, now)
      end
    end
  end

  defp persist(p, w, %{kind: kind} = r, _) when kind in ["consume", "dispatch"] do
    updated = Ledger.save(w, current: w.current + r.units)
    Ledger.event(p, "usage_changed", w.current, updated.current)

    if kind == "dispatch",
      do: {:ok, updated.current},
      else:
        {:ok,
         Repo.insert!(%{r | window_id: updated.id, state: "committed", actual_units: r.units})}
  end

  defp persist(p, w, r, now) do
    updated = Ledger.save(w, reserved: w.reserved + r.units)
    if p.meter == :concurrent, do: Ledger.event(p, "usage_changed", w.reserved, updated.reserved)

    expires =
      DateTime.add(now, @lease_seconds, :second)
      |> DateTime.to_unix(:microsecond)
      |> DateTime.from_unix!(:microsecond)

    {:ok, Repo.insert!(%{r | window_id: updated.id, state: "pending", expires_at: expires})}
  end

  @doc "Finalize reserved consumption in the original period, returning unused capacity."
  def commit(r, units, at \\ nil)

  def commit(r, units, at) when is_integer(units) and units >= 0,
    do: finish(r, "committed", units, at)

  def commit(_, _, _), do: {:error, :invalid_units}

  @doc "Release an outstanding hold or concurrent job."
  def cancel(r, at \\ nil), do: finish(r, "cancelled", 0, at)

  defp finish(receipt, state, units, at) do
    Ledger.serialized(receipt.account_id, receipt.key, at, fn now ->
      case Repo.get_by(Receipt,
             id: receipt.id,
             account_id: receipt.account_id,
             key: receipt.key,
             kind: "reserve"
           ) do
        %{state: ^state, actual_units: ^units} = r -> {:ok, r}
        %{state: "expired"} -> {:error, :expired}
        %{state: "pending", units: n} when units > n -> {:error, :over_commit}
        %{state: "pending"} = r -> settle(r, state, units, now)
        _ -> {:error, :event_conflict}
      end
    end)
  end

  defp settle(r, state, units, now) do
    w = Repo.get!(from(w in Window, lock: "FOR UPDATE"), r.window_id)

    with {:ok, p} <- Ledger.policy(r.account_id, r.key, now) do
      if p.meter == :concurrent and units > 0 do
        {:error, :invalid_meter}
      else
        after_window = Ledger.save(w, current: w.current + units, reserved: w.reserved - r.units)
        field = balance_field(p.meter)

        Ledger.event(
          %{p | period: w.period},
          "usage_changed",
          Map.fetch!(w, field),
          Map.fetch!(after_window, field)
        )

        {:ok, Ledger.save(r, state: state, actual_units: units)}
      end
    end
  end

  defp balance_field(:concurrent), do: :reserved
  defp balance_field(_), do: :current

  @doc "Repair a stored resource count from the authoritative provider under the meter lock."
  def recount(id, key) do
    Ledger.serialized(id, key, nil, fn now ->
      case Ledger.policy(id, key, now) do
        {:ok, %{meter: :resource} = p} ->
          w = Ledger.read(p)
          current = Ledger.count(p, w)
          Ledger.save(w, current: current)
          Ledger.event(p, "usage_changed", w.current, current)
          {:ok, current}

        _ ->
          {:error, :invalid_meter}
      end
    end)
  end

  @doc "Sweep expired holds. Every debit also reclaims expired capacity synchronously."
  def reconcile(at \\ DateTime.utc_now()) do
    expired =
      Repo.all(
        from r in Receipt,
          where: r.state == "pending" and r.expires_at <= ^at,
          distinct: true,
          select: {r.account_id, r.key}
      )

    Enum.each(expired, fn {id, key} -> Ledger.serialized(id, key, at, fn _ -> :ok end) end)
  end

  @doc """
  Run a database-only callback returning {:ok, result} or {:error, reason}.
  Count before and after inside the lock. Roll back growth beyond a hard limit,
  including multi-row changes. Allow shrinkage even while over the limit.
  """
  def mutate(id, key, fun) do
    Ledger.serialized(id, key, nil, fn now ->
      case Ledger.policy(id, key, now) do
        {:ok, %{meter: :resource} = p} -> mutate_resource(p, fun)
        _ -> {:error, :invalid_meter}
      end
    end)
  end

  defp mutate_resource(p, fun) do
    w = Ledger.read(p)
    previous = Ledger.count(p, w)

    case fun.() do
      {:ok, result} ->
        current = Ledger.count(p, w)
        if current > previous and Ledger.blocked?(p, current), do: Repo.rollback(:limit_exceeded)
        Ledger.save(w, current: current)
        Ledger.event(p, "usage_changed", previous, current)
        {:ok, result}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end
end
