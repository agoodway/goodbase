defmodule GoodBase.Usage.Ledger do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.AccountProfiles.{Catalog, Resolver, Store}
  alias GoodBase.Repo
  alias GoodBase.Usage.{Receipt, Window}

  @doc "Serialize changes per account and meter and release expired holds first."
  def serialized(id, key, at, fun) do
    Repo.transact(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", [
        "usage:" <> Ecto.UUID.cast!(id) <> ":" <> key
      ])

      now = at || DateTime.utc_now()
      expire(id, key, now)
      {:ok, fun.(now)}
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Load the current limit and its UTC window."
  def policy(id, key, at) do
    with {:ok, %{kind: :limit} = definition} <- Catalog.fetch(key),
         layers = Store.layers(id, at),
         {:ok, alerts} <- Catalog.fetch("alerts"),
         {:ok, %{value: settings}} <- Resolver.decide(alerts, layers),
         {:ok, %{value: limit}} when limit == "unlimited" or (is_integer(limit) and limit >= 0) <-
           Resolver.decide(definition, layers) do
      {period, reset} = Window.bounds(definition, at)

      {:ok,
       %{
         id: id,
         key: key,
         limit: limit,
         alerts: settings,
         period: period,
         reset: reset,
         mode: definition.mode,
         meter: definition.meter,
         provider: definition.provider
       }}
    else
      _ -> {:error, :invalid_meter}
    end
  end

  @doc "Read the stored window or initialize an empty balance."
  def read(p) do
    Repo.get_by(Window, account_id: p.id, key: p.key, period: p.period) ||
      %Window{account_id: p.id, key: p.key, period: p.period}
  end

  @doc "Count a dispatch without a meter lock when neither limits nor alerts depend on the total."
  def increment(p) do
    window = %Window{account_id: p.id, key: p.key, period: p.period, current: 1}

    updated =
      Repo.insert!(window,
        on_conflict: [inc: [current: 1]],
        conflict_target: [:account_id, :key, :period],
        returning: [:current]
      )

    {:ok, updated.current}
  end

  @doc "Serialize read-modify-write changes with atomic dispatch increments, including the first insert."
  def lock_window(%{key: key} = p) when key in ["usage.api", "usage.mcp"] do
    query =
      from w in Window,
        where: w.account_id == ^p.id and w.key == ^key and w.period == ^p.period,
        lock: "FOR UPDATE"

    Repo.one(query) || create_window(p, query)
  end

  def lock_window(p), do: read(p)

  defp create_window(p, query) do
    Repo.insert!(%Window{account_id: p.id, key: p.key, period: p.period}, on_conflict: :nothing)
    Repo.one!(query)
  end

  @doc "Persist the new balance under the meter lock."
  def save(%Window{id: nil} = window, attrs), do: Repo.insert!(struct!(window, attrs))
  def save(window, attrs), do: window |> Ecto.Changeset.change(attrs) |> Repo.update!()

  @doc "Read the live count or recorded consumption."
  def count(%{meter: :resource} = p, _window) do
    case p.provider.count(p.id) do
      n when is_integer(n) and n >= 0 -> n
      _ -> Repo.rollback(:invalid_resource_count)
    end
  end

  def count(_, window), do: window.current

  @doc "Sum the outstanding unexpired reservations."
  def reserved(%Window{id: nil}, _), do: 0

  def reserved(window, at) do
    Repo.one(
      from r in Receipt,
        where: r.window_id == ^window.id and r.state == "pending" and r.expires_at > ^at,
        select: type(coalesce(sum(r.units), 0), :integer)
    )
    |> trunc()
  end

  defp expire(id, key, at) do
    pending =
      from r in Receipt,
        where:
          r.account_id == ^id and r.key == ^key and r.state == "pending" and r.expires_at <= ^at,
        select: {r.window_id, r.units}

    {_, expired} = Repo.update_all(pending, set: [state: "expired"])

    Enum.each(expired, fn {window_id, units} ->
      Repo.update_all(from(w in Window, where: w.id == ^window_id), inc: [reserved: -units])
    end)
  end

  @doc "Return whether the proposed total exceeds a hard limit."
  def blocked?(%{mode: :hard, limit: limit}, total) when is_integer(limit), do: total > limit
  def blocked?(_, _), do: false

  @doc "Record a usage event in the same transaction as the balance."
  def event(_, "usage_changed", n, n), do: :ok
  def event(%{mode: :monitor}, _, _, _), do: :ok
  def event(%{limit: "unlimited"}, _, _, _), do: :ok

  def event(p, kind, previous, current) do
    if relevant?(p, kind, previous, current), do: enqueue(p, kind, previous, current)
  end

  defp relevant?(p, "usage_blocked", _, _), do: p.alerts["blocked"] == true

  defp relevant?(p, "usage_changed", previous, current) do
    Enum.any?(Map.get(p.alerts, "thresholds", []), fn t ->
      previous * 100 < p.limit * t and current * 100 >= p.limit * t
    end)
  end

  defp enqueue(p, kind, previous, current) do
    payload = %{
      key: p.key,
      period: DateTime.to_iso8601(p.period),
      previous: previous,
      current: current,
      limit: p.limit,
      meter: to_string(p.meter)
    }

    Repo.insert_all("account_profile_events", [
      %{
        id: Ecto.UUID.bingenerate(),
        account_id: Ecto.UUID.dump!(p.id),
        kind: kind,
        payload: payload
      }
    ])
  end
end
