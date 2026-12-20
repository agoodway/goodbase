defmodule GoodBase.Spending.CategoryBackfill do
  @moduledoc "Restartable monthly allocation migration for a fenced installation."
  import Ecto.Query
  alias GoodBase.DataMigration.{Approval, Definition, Run}
  alias GoodBase.Repo
  alias GoodBase.Spending.{Call, Categories, Execution, Ledger, Window}

  @doc "Pass operations: reviewed_map and optionally limit: rows. Repeat until zero."
  def run(opts) do
    operations = Keyword.fetch!(opts, :operations)
    limit = Keyword.get(opts, :limit, 100)

    Repo.transact(fn ->
      Ledger.lock()
      with {:ok, count, _entries, _cursor} <- do_batch(operations, limit, nil), do: {:ok, count}
    end)
  end

  @doc "Apply one reviewed batch inside the checkpoint transaction. Roll back on error."
  @spec batch(map(), pos_integer(), struct()) ::
          {:ok, non_neg_integer(), non_neg_integer()} | {:error, atom()}
  def batch(operations, 100, %Approval{} = approval) do
    with {:ok, count, entries, _next} <- batch(operations, 100, approval, nil),
         do: {:ok, count, entries}
  end

  @doc "Apply one keyset-bounded reviewed batch inside the checkpoint transaction."
  @spec batch(map(), pos_integer(), struct(), map() | nil) ::
          {:ok, non_neg_integer(), non_neg_integer(), map() | :done} | {:error, atom()}
  def batch(operations, 100, %Approval{} = approval, cursor) do
    with true <- Repo.managed_transaction?(),
         %{status: :running} <- Repo.get(Run, approval.run_id),
         {%{paused: true, revision: revision},
          %{approval_id: id, expected_revision: mark, journal_revision: mark}} <-
           Ledger.lock_for_review(),
         true <- id == approval.id and revision == approval.fence_revision,
         ^approval <- Approval.latest(approval.run_id),
         true <-
           is_nil(approval.revoked_at) and DateTime.after?(approval.expires_at, Ledger.now()),
         true <- Definition.digest({approval.run_id, operations}) == approval.input_digest do
      do_batch(operations, 100, cursor)
    else
      _ -> {:error, :ineligible}
    end
  end

  defp do_batch(operations, limit, cursor) do
    unless is_integer(limit) and limit in 1..1000 and is_map(operations),
      do: throw(:invalid)

    validate_operations!(operations)

    case cursor do
      %{"phase" => "calls", "after_id" => after_id} ->
        batch_calls(limit, after_id)

      %{"phase" => "verify"} ->
        verify_remaining()

      %{"phase" => "executions", "after_id" => after_id} ->
        batch_executions(operations, limit, after_id)

      nil ->
        batch_executions(operations, limit, nil)

      _ ->
        throw(:invalid)
    end
  catch
    reason when reason in [:conflict, :invalid, :unmapped] -> {:error, reason}
  end

  defp batch_executions(operations, limit, after_id) do
    base = from e in Execution, where: is_nil(e.category), order_by: e.id, limit: ^limit
    query = if after_id, do: where(base, [e], e.id > ^after_id), else: base
    executions = Repo.all(query)

    Enum.each(executions, fn e ->
      slug = Map.get(operations, e.operation) || throw(:unmapped)
      Repo.update!(Ecto.Changeset.change(e, category: slug))
    end)

    count = length(executions)
    remaining = limit - count

    if remaining == 0 do
      {:ok, count, 0, %{"phase" => "executions", "after_id" => List.last(executions).id}}
    else
      calls = remaining_calls(remaining, nil)
      entries = Enum.count(calls, &allocate/1)

      next =
        cond do
          calls != [] -> %{"phase" => "calls", "after_id" => elem(List.last(calls), 0).id}
          count > 0 -> %{"phase" => "verify"}
          true -> :done
        end

      {:ok, count + length(calls), entries, next}
    end
  end

  defp batch_calls(limit, after_id) do
    calls = remaining_calls(limit, after_id)
    entries = Enum.count(calls, &allocate/1)

    if calls != [] do
      {:ok, length(calls), entries,
       %{"phase" => "calls", "after_id" => elem(List.last(calls), 0).id}}
    else
      verify_remaining()
    end
  end

  defp verify_remaining do
    if Repo.exists?(from e in Execution, where: is_nil(e.category)) do
      throw(:unmapped)
    end

    case remaining_calls(1, nil) do
      [] ->
        {:ok, 0, 0, :done}

      calls ->
        entries = Enum.count(calls, &allocate/1)
        {:ok, length(calls), entries, %{"phase" => "verify"}}
    end
  end

  defp remaining_calls(remaining, after_id) do
    base =
      from c in Call,
        join: e in Execution,
        on: c.execution_id == e.id,
        where:
          is_nil(c.category) or c.category != e.category or
            fragment(
              "(SELECT count(*) FROM unnest(?) AS k WHERE strpos(k, '/financial/') > 0) > 2",
              c.allocations
            ) or
            ((c.state != "cancelled" or c.units != ^%{}) and
               not fragment(
                 """
                 ? @> ARRAY[
                   'month/' || to_char(?, 'YYYY-MM-01') || '/financial/' || ?::text || '/total',
                   'month/' || to_char(?, 'YYYY-MM-01') || '/financial/' || ?::text || '/category/' || ?
                 ]
                 """,
                 c.allocations,
                 c.period,
                 e.account_id,
                 c.period,
                 e.account_id,
                 e.category
               )),
        order_by: c.id,
        limit: ^remaining,
        select: {c, e}

    query = if after_id, do: where(base, [c], c.id > ^after_id), else: base
    Repo.all(query)
  end

  defp validate_operations!(operations) do
    allowed = Categories.all()
    Enum.each(operations, fn {_name, slug} -> unless slug in allowed, do: throw(:invalid) end)
    check_operation_conflicts!(operations, Map.keys(operations))
  end

  defp check_operation_conflicts!(_, []), do: :ok

  defp check_operation_conflicts!(operations, names) do
    pairs =
      Repo.all(
        from e in Execution,
          where: not is_nil(e.category) and e.operation in ^names,
          distinct: [e.operation, e.category],
          select: {e.operation, e.category}
      )

    if Enum.any?(pairs, fn {op, cat} -> Map.fetch!(operations, op) != cat end),
      do: throw(:conflict)
  end

  defp allocate({call, exec}) do
    if call.category not in [nil, exec.category] or
         Enum.any?(call.allocations, &String.contains?(&1, "/financial/")),
       do: throw(:conflict)

    changes = Ecto.Changeset.change(call, category: exec.category)

    if call.state == "cancelled" and call.units == %{} do
      Repo.update!(changes)
      false
    else
      keys =
        for suffix <- ["total", "category/" <> exec.category],
            do: Window.bucket("monthly", call.period, "financial/#{exec.account_id}/#{suffix}")

      revision = call.revision + 1

      Repo.update!(
        Ecto.Changeset.change(changes,
          allocations: Enum.sort(call.allocations ++ keys),
          revision: revision
        )
      )

      Ledger.journal(call.id, revision, "backfill_allocation", %{
        before: %{},
        after: call.units,
        buckets: keys
      })

      Enum.each(keys, &increment(&1, call.units))
      true
    end
  end

  defp increment(key, units) do
    prior =
      Repo.one(from b in "spending_buckets", where: b.key == ^key, select: b.exposure) || %{}

    Repo.insert_all("spending_buckets", [%{key: key, exposure: Ledger.add(prior, units)}],
      conflict_target: [:key],
      on_conflict: {:replace, [:exposure]}
    )
  end
end
