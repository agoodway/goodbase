defmodule GoodBase.Spending.AlertSink do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.AccountProfiles.Resolver
  alias GoodBase.Accounts.AccountUser
  alias GoodBase.{Authorization, Notifications, Repo, Spending}
  alias GoodBase.Spending.Ledger

  @financial ~r"\Amonth/\d{4}-\d\d-01/financial/([0-9a-f-]{36})/(total|category/[a-z][a-z0-9_]{0,31})/money/(80|100)\z"
  @doc "Whether the maintenance worker has an operator sink or due financial notices."
  def enabled? do
    operator() != nil or
      Repo.exists?(
        from a in "spending_alerts",
          where:
            like(a.key, "month/%/financial/%/money/%") and a.attempts < 8 and
              a.due_at <= fragment("clock_timestamp()")
      )
  end

  @doc "Optional installation-wide sink."
  def operator do
    sink = Keyword.get(Application.get_env(:goodbase, Spending, []), :alert_sink)
    if is_atom(sink) and sink not in [nil, true, false], do: sink
  end

  @doc "Commit per-recipient notices before trying the external operator sink."
  def deliver(key, sink) do
    with :ok <- members(key) do
      if sink, do: sink.deliver(key), else: :ok
    end
  end

  defp members(key) do
    with [_, id, suffix, threshold] <- Regex.run(@financial, key),
         {:ok, ^id} <- Ecto.UUID.cast(id) do
      params = %{
        "event" => "threshold",
        "key" => "spending.monthly." <> String.replace(suffix, "/", "."),
        "threshold" => String.to_integer(threshold)
      }

      {:ok, :done} =
        Repo.transact(fn ->
          notify(id, params, key)
          {:ok, :done}
        end)

      :ok
    else
      _ -> :ok
    end
  end

  defp notify(id, params, key) do
    case Resolver.resolve(id, "alerts", Ledger.now()) do
      {:ok, %{value: %{"spending_thresholds" => true}}} ->
        users =
          Repo.all(
            from a in AccountUser,
              where: a.account_id == ^id and is_nil(a.locked_at),
              select: a.user_id
          )

        for user <- Authorization.member_user_ids(id, users, "spending:view") do
          insert(id, user, params, key)
        end

      _ ->
        :ok
    end
  end

  defp insert(id, user, params, key) do
    identity = key <> "/" <> user

    if match?(
         {1, _},
         Repo.insert_all("spending_alert_deliveries", [%{identity: identity}],
           on_conflict: :nothing
         )
       ) do
      Notifications.notify(id, "account_profiles:spending", [user],
        params: params,
        dedupe_key: Base.encode16(:crypto.hash(:sha256, identity))
      )
    end
  end
end
