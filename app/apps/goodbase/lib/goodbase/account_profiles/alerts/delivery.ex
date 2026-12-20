defmodule GoodBase.AccountProfiles.Alerts.Delivery do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.{AccountProfiles, Authorization, Notifications, Repo, Usage}
  alias GoodBase.AccountProfiles.{Assignment, Override, Profile}
  alias GoodBase.Accounts.{AccountUser, User}

  @doc "Process pending outbox rows and check visible exceptions at the given UTC time."
  def run(at) do
    count = drain(at, System.monotonic_time(:second) + 45, 0)
    expirations(at)
    %{processed: count}
  end

  defp drain(at, deadline, processed) do
    {:ok, count} =
      Repo.transact(fn ->
        events =
          Repo.all(
            from e in "account_profile_events",
              where: is_nil(e.processed_at),
              order_by: [e.inserted_at, e.id],
              limit: 250,
              lock: "FOR UPDATE SKIP LOCKED",
              select: %{
                id: e.id,
                account_id: type(e.account_id, :binary_id),
                kind: e.kind,
                data: e.payload
              }
          )

        Enum.each(events, &dispatch(&1, at))
        ids = Enum.map(events, & &1.id)

        Repo.update_all(from(e in "account_profile_events", where: e.id in ^ids),
          set: [processed_at: at]
        )

        {:ok, length(events)}
      end)

    if count == 250 and System.monotonic_time(:second) < deadline,
      do: drain(at, deadline, processed + count),
      else: processed + count
  end

  defp policy(id, at) do
    {:ok, %{value: policy}} = AccountProfiles.resolve(id, "alerts", at)
    policy
  end

  defp dispatch(%{kind: "orphan", data: data, id: event}, _) do
    if match?(%{state: "orphaned"}, Repo.get(Profile, data["profile_id"])) do
      notify(nil, operators(), %{"event" => "orphan"}, event)
    end
  end

  defp dispatch(%{kind: "assignment", account_id: id, data: data, id: event}, at) do
    settings = policy(id, at)
    current = Repo.get(Assignment, id)

    if settings["assignment"] && (current && current.profile_id) == data["profile_id"] do
      send_notice(id, settings, %{"event" => "assignment"}, event)
    end
  end

  defp dispatch(%{kind: kind, account_id: id, data: data, id: event}, at)
       when kind in ~w(usage_changed usage_blocked) do
    key = data["key"]

    with {:ok, status} <- Usage.status(id, key, at),
         true <- status.mode != :monitor and status.limit == data["limit"],
         true <- DateTime.to_iso8601(status.period) == data["period"] do
      settings = policy(id, at)
      identity = {key, data["period"]}

      cond do
        kind == "usage_changed" ->
          thresholds(id, settings, data, identity, event)

        settings["blocked"] ->
          send_notice(id, settings, %{"event" => "blocked", "key" => key}, identity)

        true ->
          :ok
      end
    end
  end

  defp dispatch(_, _), do: :ok

  defp thresholds(id, settings, data, identity, event) do
    for t <- Map.get(settings, "thresholds", []),
        data["previous"] * 100 < data["limit"] * t,
        data["current"] * 100 >= data["limit"] * t do
      instance = if data["meter"] in ["resource", "concurrent"], do: event, else: identity

      send_notice(
        id,
        settings,
        %{"event" => "threshold", "threshold" => t, "key" => data["key"]},
        instance
      )
    end
  end

  defp expirations(at) do
    query =
      from o in Override,
        left_join: sent in "account_profile_deliveries",
        on: sent.identity == fragment("'expiry:' || ?::text || ':' || ?::text", o.id, o.revision),
        where: not is_nil(o.expires_at) and not o.internal and is_nil(sent.identity),
        order_by: o.id,
        select: o.id

    Enum.each(Repo.all(query), &process_expiry(&1, at))
  end

  defp process_expiry(id, at) do
    Repo.transact(fn ->
      if row =
           Repo.one(
             from o in Override,
               where: o.id == ^id and not o.internal and not is_nil(o.expires_at),
               lock: "FOR UPDATE"
           ) do
        expiry(row, at)
      end

      {:ok, :done}
    end)
  end

  defp expiry(row, at) do
    settings = policy(row.account_id, at)
    seconds = DateTime.diff(row.expires_at, at, :microsecond)

    lead =
      settings
      |> Map.get("reminders", [])
      |> Enum.filter(&(&1 * 1_000_000 >= seconds))
      |> Enum.min(fn -> nil end)

    identity = {row.id, row.revision, row.expires_at}

    cond do
      seconds <= 0 ->
        if match?({1, _}, insert_delivery("expiry:#{row.id}:#{row.revision}")) &&
             settings["expiration"] do
          send_notice(
            row.account_id,
            settings,
            %{"event" => "expired", "key" => row.key},
            identity
          )
        end

      seconds > 0 && lead ->
        send_notice(
          row.account_id,
          settings,
          %{"event" => "reminder", "key" => row.key},
          {identity, lead}
        )

      true ->
        :ok
    end
  end

  defp send_notice(id, settings, params, identity) do
    groups = Map.get(settings, "recipients", ["admins"])

    users =
      Repo.all(
        from a in AccountUser,
          where: a.account_id == ^id and is_nil(a.locked_at),
          select: a.user_id
      )

    users =
      case params["key"] do
        "spending.monthly." <> _ -> Authorization.member_user_ids(id, users, "spending:view")
        _ -> users
      end

    cond do
      "members" in groups ->
        notify(id, users, params, identity)

      "admins" in groups ->
        notify(id, Authorization.member_user_ids(id, users, "members:invite"), params, identity)

      true ->
        :ok
    end

    if "operators" in groups, do: notify(nil, operators(), params, {id, identity})
  end

  defp operators, do: Repo.all(from u in User, where: u.superadmin, select: u.id)

  defp notify(id, users, params, identity) do
    kind =
      cond do
        is_nil(id) -> "operations"
        match?("spending.monthly." <> _, params["key"]) -> "spending"
        params["event"] in ["threshold", "blocked"] -> "usage"
        true -> "changes"
      end

    for user <- users do
      key =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary({id, user, params, identity}, [:deterministic])
        )
        |> Base.encode16()

      if match?({1, _}, insert_delivery(key)) do
        Notifications.notify(id, "account_profiles:" <> kind, [user],
          params: params,
          dedupe_key: key
        )
      end
    end
  end

  defp insert_delivery(key),
    do: Repo.insert_all("account_profile_deliveries", [%{identity: key}], on_conflict: :nothing)
end
