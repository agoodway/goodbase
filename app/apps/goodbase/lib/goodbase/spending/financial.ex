defmodule GoodBase.Spending.Financial do
  @moduledoc false
  alias GoodBase.AccountProfiles.Financial, as: Policy
  alias GoodBase.AccountProfiles.Store
  alias GoodBase.Repo
  alias GoodBase.Spending.{Ledger, Window}

  @doc "Lock the policy snapshot after authority and ledger checks, then sample the primary clock."
  def read(scope, op) do
    Ledger.lock()
    Store.lock_shared!()
    now = Ledger.now()
    time = DateTime.to_unix(now)
    unless op.starts <= time and time < op.ends, do: Repo.rollback(:unpriced)
    check_grant!(scope.execution, now)
    {now, scope.account.id, op.category}
  end

  defp check_grant!(nil, _), do: :ok

  defp check_grant!(%{grant: grant}, now) do
    case grant[:expires_at] do
      nil -> :ok
      expiry -> unless DateTime.after?(expiry, now), do: Repo.rollback(:forbidden)
    end
  end

  @doc "Resolve the independent account and category ceilings."
  def snapshot({at, account, category}) do
    case Policy.snapshot(account, category, at) do
      {:ok, p} ->
        targets = %{
          "financial/#{account}/total" => limit(p.total.value),
          "financial/#{account}/category/#{category}" => limit(p.category.value)
        }

        %{profile_id: p.profile_id, fingerprint: Base.encode16(p.fingerprint), targets: targets}

      _ ->
        Repo.rollback(:unpriced)
    end
  end

  @doc "Use both pinned and current ceilings for each monthly bucket."
  def quote(snapshot, exec, period) do
    limits =
      Map.new(snapshot.targets, fn {target, current} ->
        pinned = Map.get(exec.ceilings, target, %{})

        {Window.bucket("monthly", period, target),
         Map.merge(pinned, current, fn _, a, b -> min(a, b) end)}
      end)

    %{"fingerprint" => snapshot.fingerprint, "financial_limits" => limits}
  end

  defp limit("unlimited"), do: %{}
  defp limit(0), do: %{"money" => 0, "calls" => 0}
  defp limit(n), do: %{"money" => n}
end
