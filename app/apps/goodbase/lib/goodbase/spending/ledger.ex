defmodule GoodBase.Spending.Ledger do
  @moduledoc false
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Spending.{Call, Control, Window}

  # All mutations lock the same installation row first, including settlement
  # while paused. The row exists before the first successful admission.
  @doc "Serializes spending mutations until the outer transaction ends."
  def lock do
    Repo.insert!(%Control{target: "installation", limits: %{}}, on_conflict: :nothing)
    {control, fence} = lock_for_review()
    if fence.approval_id, do: Repo.rollback(:paused)
    control
  end

  @doc "Lock in writer order without creating a control during read-only financial review."
  @spec lock_for_review() :: {struct() | nil, map()}
  def lock_for_review do
    control = Repo.one(from c in Control, where: c.target == "installation", lock: "FOR UPDATE")

    fence =
      Repo.one!(
        from f in "spending_category_fence",
          select: map(f, [:approval_id, :journal_revision, :expected_revision]),
          lock: "FOR UPDATE"
      )

    {control, fence}
  end

  @doc "Reads wall time from the writable primary."
  def now do
    %{rows: [[time]]} = Repo.query!("SELECT clock_timestamp()")
    time
  end

  @doc "Enqueues an operator event once per key."
  def alert(key), do: Repo.insert_all("spending_alerts", [%{key: key}], on_conflict: :nothing)

  @doc "Appends one immutable event per subject revision."
  def journal(subject, revision, event, details) do
    Repo.insert_all("spending_journal", [
      %{subject: subject, revision: revision, event: event, details: details}
    ])
  end

  @doc "Requires every applicable control to be configured and active."
  def controls(targets) do
    Map.new(targets, fn target ->
      c = Repo.get(Control, target)
      if !c || c.paused || c.limits == %{}, do: Repo.rollback(:paused)
      {target, c}
    end)
  end

  @doc "Inserts the call, exposures and initial journal entry atomically."
  def reserve(call, limits) do
    call = Repo.insert!(call)
    apply_delta(call, %{}, limits)
    record(call, %{}, %{})
  end

  @doc "Rechecks total exposure against current ceilings."
  def check(call, limits), do: apply_delta(call, call.units, limits)

  @doc "Applies a state change and its exposure difference under lock."
  def transition(call, state, changes, details \\ %{}) do
    next =
      call
      |> Ecto.Changeset.change(Map.merge(changes, %{state: state, revision: call.revision + 1}))
      |> Repo.update!()

    if next.units != call.units, do: apply_delta(next, call.units, nil)
    record(next, call.units, details)
  end

  defp record(call, old, details) do
    journal(
      call.id,
      call.revision,
      call.state,
      Map.merge(details, %{
        before: old,
        after: call.units,
        buckets: call.allocations,
        evidence: call.evidence
      })
    )

    call
  end

  @doc "Adds two quantity vectors."
  def add(a, b), do: Map.merge(a, b, fn _, x, y -> x + y end)
  @doc "Calculates the signed change between vectors."
  def subtract(a, b), do: add(a, Map.new(b, fn {k, v} -> {k, -v} end))

  defp apply_delta(call, old, limits) do
    delta = subtract(call.units, old)

    Enum.each(call.allocations, fn key ->
      prior =
        Repo.one(from b in "spending_buckets", where: b.key == ^key, select: b.exposure) || %{}

      next = add(prior, delta)
      if Enum.any?(Map.values(next), &(&1 < 0)), do: Repo.rollback(:drift)
      if limits, do: enforce(key, next, Map.fetch!(limits, key))

      Repo.insert_all("spending_buckets", [%{key: key, exposure: next}],
        conflict_target: [:key],
        on_conflict: {:replace, [:exposure]}
      )
    end)
  end

  @doc "Record upward crossings on actual charges, including late corrections, without enforcing limits."
  def overrun_alerts(call, increase) do
    for {key, %{"money" => limit}} <- call.quote["financial_limits"] || %{} do
      exposure = Repo.one!(from b in "spending_buckets", where: b.key == ^key, select: b.exposure)
      used = exposure["money"]

      for n <- [80, 100],
          (used - increase) * 100 < limit * n and used * 100 >= limit * n,
          do: alert("#{key}/money/#{n}")
    end
  end

  defp enforce(key, next, limits) do
    Enum.each(limits, fn {unit, limit} ->
      used = Map.get(next, unit, 0)

      if used > limit, do: deny(key)

      for threshold <- [80, 100], used > 0, used * 100 >= threshold * limit do
        alert("#{key}/#{unit}/#{threshold}")
      end
    end)
  end

  defp deny("lifetime/" <> _), do: Repo.rollback(:execution_limit)

  defp deny(key) do
    {window, reset} = Window.reset(key)
    Repo.rollback({:period_limit, key, reset, window})
  end

  @doc "Projects only account-visible fields."
  def receipt(%Call{} = call), do: Map.take(call, [:id, :state, :period, :revision, :units])
end
