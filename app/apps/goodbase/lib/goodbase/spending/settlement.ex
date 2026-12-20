defmodule GoodBase.Spending.Settlement do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.{Audit, Repo}
  alias GoodBase.Spending.{Access, Call, Control, Ledger, Price}

  @doc "Loads a call or aborts the transaction."
  def fetch(id), do: Repo.get(Call, id) || Repo.rollback(:not_found)

  @doc "Settles trusted evidence once against the original quote."
  def finalize(call, result) do
    Repo.transact(fn ->
      Ledger.lock()
      current = fetch(call.id)

      settle(current, call.revision, normalize(result, current))
    end)
  end

  defp settle(
         %{state: state, units: units, evidence: evidence} = call,
         _,
         {:ok, state, units, evidence, outcome}
       ),
       do: {:ok, {call, outcome}}

  defp settle(%{revision: revision, state: state} = call, revision, result)
       when state in ["sending", "uncertain"] do
    case result do
      {:ok, next, units, evidence, outcome} ->
        {:ok, {apply_charge(call, next, units, evidence, %{}), outcome}}

      :unknown ->
        {:ok, {uncertain(call), :unknown}}
    end
  end

  defp settle(call, _, _) do
    Ledger.alert("conflict/" <> call.id)
    {:ok, {call, :unknown}}
  end

  defp normalize({:confirmed, outcome, usage, evidence}, call) do
    with true <- Access.label?(evidence),
         {:ok, units} <- Price.charge(call.quote["lines"], usage) do
      {:ok, "confirmed", units, evidence, outcome}
    else
      _ -> :unknown
    end
  end

  defp normalize({:unbilled, evidence}, _) do
    if Access.label?(evidence),
      do: {:ok, "unbilled", %{"calls" => 1, "money" => 0}, evidence, :unbilled},
      else: :unknown
  end

  defp normalize(_, _), do: :unknown

  @doc "Records an audited administrative disposition."
  def resolve(actor, id, revision, decision, evidence, reason) do
    Access.admin(actor, fn ->
      Ledger.lock()
      call = fetch(id)
      unless Access.label?(evidence) and Access.label?(reason), do: Repo.rollback(:invalid)
      if call.revision != revision, do: Repo.rollback(:stale)
      unless call.state in ["uncertain", "estimated"], do: Repo.rollback(:conflict)
      {state, units} = disposition(call, decision)
      details = %{actor: actor.user.id, reason: reason}
      next = apply_charge(call, state, units, evidence, details)

      Audit.log(actor, "spending.resolve", {"spending_call", id},
        metadata: %{
          "reason" => reason,
          "revision" => next.revision,
          "before" => call.units,
          "after" => units,
          "evidence" => evidence
        }
      )

      {:ok, Ledger.receipt(next)}
    end)
  end

  defp disposition(%{state: "uncertain"} = call, :estimate), do: {"estimated", call.units}
  defp disposition(_, :unbilled), do: {"unbilled", %{"money" => 0, "calls" => 1}}

  defp disposition(call, {:confirmed, usage}) do
    case Price.charge(call.quote["lines"], usage) do
      {:ok, units} -> {"confirmed", units}
      _ -> Repo.rollback(:invalid)
    end
  end

  defp disposition(_, _), do: Repo.rollback(:invalid)

  defp apply_charge(call, state, units, evidence, details) do
    if Enum.any?(units, fn {k, v} -> v > call.quote["maximum"][k] end) do
      control = Repo.get!(Control, "sku/" <> call.quote["sku"])
      Access.save(control, %{paused: true}, %{reason: "overrun", call: call.id})
      Ledger.alert("overrun/" <> call.id)
    end

    next =
      Ledger.transition(call, state, %{units: units, evidence: evidence, due_at: nil}, details)

    if units["money"] > call.units["money"],
      do: Ledger.overrun_alerts(next, units["money"] - call.units["money"])

    next
  end

  defp uncertain(call) do
    Ledger.alert("uncertain/" <> call.id)
    Ledger.transition(call, "uncertain", %{due_at: DateTime.add(Ledger.now(), 60)})
  end

  @doc "Releases only an unclaimed reservation."
  def cancel(id) do
    Repo.transact(fn ->
      Ledger.lock()
      call = fetch(id)

      if call.state == "reserved",
        do: Ledger.transition(call, "cancelled", %{units: %{}, due_at: nil})

      {:ok, :done}
    end)
  end

  @doc "Processes up to 100 expired reservations or overdue sends."
  def sweep do
    Repo.transact(fn ->
      Ledger.lock()
      now = Ledger.now()

      due =
        Repo.all(
          from c in Call,
            where: c.state in ["sending", "reserved"] and c.due_at <= ^now,
            order_by: c.due_at,
            limit: 100,
            lock: "FOR UPDATE SKIP LOCKED"
        )

      Enum.each(due, fn
        %{state: "reserved"} = c -> Ledger.transition(c, "cancelled", %{units: %{}, due_at: nil})
        c -> uncertain(c)
      end)

      {:ok, length(due)}
    end)
  end
end
