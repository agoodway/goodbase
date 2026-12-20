defmodule GoodBase.DataMigration.Consumers.SpendingCategories do
  @moduledoc """
  Manual category cutover. Pause installation admission, drain sends and
  reservations, isolate old writers and direct credentials on every host,
  then stop sweep and reconciliation before requesting review. Configure
  GoodBase.Spending with maintenance: [sweep: 0, reconcile: 0] and
  category_backfill: [operations: reviewed_map, old_writers_isolated: true,
  credentials_isolated: true]. Approval attests to these external steps.

  To abandon, use Operations.command(admin, id, revision, :revoke). This
  audits the actor and releases the fence even after expiry or journal drift.
  Retain committed history. Admission stays paused. Before restoring writes,
  require authenticated Spending.verify/3 and the spending runbook sign-off.
  """
  use GoodBase.DataMigration,
    owner: "goodbase.spending",
    version: 1,
    phase: :background,
    policy: :once,
    trigger: :manual,
    batch_size: 100

  import Ecto.Query
  alias GoodBase.DataMigration.{Approval, Definition, Run}
  alias GoodBase.{Repo, Spending}

  alias GoodBase.Spending.{
    Access,
    Call,
    Categories,
    CategoryBackfill,
    Control,
    Execution,
    Ledger,
    Maintenance
  }

  @fence "spending_category_fence"

  @doc "Bind the review to the installation pause, external isolation and reviewed map."
  @spec approval_inputs(Run.t()) :: {:ok, map()} | {:error, :ineligible}
  def approval_inputs(run) do
    with {:ok, operations} <- settings(),
         {%{paused: true, revision: revision}, fence} <- Ledger.lock_for_review(),
         {:ok, mark} <- watermark(Approval.latest(run.id), fence),
         true <- drained?(),
         false <-
           Repo.exists?(
             from e in Execution,
               where: is_nil(e.category) and e.operation not in ^Map.keys(operations)
           ) do
      {:ok,
       %{
         financial: true,
         input_digest: Definition.digest({run.id, operations}),
         fence_revision: revision,
         journal_watermark: mark,
         summary:
           "Confirm old writers and credentials are isolated and maintenance stopped. " <>
             (operations |> Enum.sort() |> Enum.map_join(", ", fn {k, v} -> "#{k} → #{v}" end))
       }}
    else
      _ -> {:error, :ineligible}
    end
  end

  defp settings do
    opts = Application.get_env(:goodbase, Spending, [])
    review = opts[:category_backfill]
    operations = review[:operations]
    maintenance = opts[:maintenance]

    if review[:old_writers_isolated] == true and review[:credentials_isolated] == true and
         maintenance[:sweep] == 0 and maintenance[:reconcile] == 0 and
         is_map(operations) and
         Enum.all?(operations, fn {k, v} -> is_binary(k) and v in Categories.all() end),
       do: {:ok, operations},
       else: {:error, :ineligible}
  end

  defp drained?, do: not Repo.exists?(from c in Call, where: c.state in ["reserved", "sending"])

  defp watermark(
         %{revoked_at: nil, id: id, journal_watermark: mark},
         %{approval_id: id, journal_revision: rev, expected_revision: rev}
       ),
       do: {:ok, mark}

  defp watermark(%{revoked_at: nil}, _), do: :lost
  defp watermark(_, %{approval_id: nil, journal_revision: rev}), do: {:ok, Integer.to_string(rev)}
  defp watermark(_, _), do: :busy

  @doc "Install the durable fence in the authenticated approval transaction."
  @spec approval_granted(Run.t(), Approval.t()) :: :ok | {:error, :ineligible}
  def approval_granted(run, a) do
    with {%{paused: true, revision: revision}, %{approval_id: nil, journal_revision: mark}} <-
           Ledger.lock_for_review(),
         true <-
           a.run_id == run.id and a.fence_revision == revision and
             a.journal_watermark == Integer.to_string(mark) do
      {1, _} = Repo.update_all(@fence, set: [approval_id: a.id, expected_revision: mark])
      :ok
    else
      _ -> {:error, :ineligible}
    end
  end

  @doc "Abandon under the authenticated revocation transaction, retaining the pause."
  @spec approval_revoked(Run.t(), Approval.t()) :: :ok | {:error, :ineligible}
  def approval_revoked(run, a) do
    case Ledger.lock_for_review() do
      {%Control{} = control, %{approval_id: id}} when a.run_id == run.id and id in [nil, a.id] ->
        unless control.paused do
          Access.save(control, %{paused: true}, %{reason: "backfill_abandoned", run: run.id})
        end

        release()

      _ ->
        {:error, :ineligible}
    end
  end

  defp release do
    {1, _} = Repo.update_all(@fence, set: [approval_id: nil, expected_revision: nil])
    :ok
  end

  @doc "Classify why an active financial approval failed precondition checks."
  @spec approval_failure(Run.t(), Approval.t()) :: atom()
  def approval_failure(run, a) do
    {control, fence} = Ledger.lock_for_review()
    classify_failure(run, a, control, fence)
  end

  defp classify_failure(_run, %{id: id}, _control, %{
         approval_id: id,
         journal_revision: jrev,
         expected_revision: erev
       })
       when jrev != erev,
       do: :journal_changed

  defp classify_failure(
         run,
         %{id: id, fence_revision: rev, input_digest: digest},
         %{paused: true, revision: rev},
         %{approval_id: id}
       ) do
    case settings() do
      {:ok, ops} ->
        if Definition.digest({run.id, ops}) != digest,
          do: :missing_mapping,
          else: :ineligible

      _ ->
        :missing_mapping
    end
  end

  defp classify_failure(_, _, _, _), do: :fence_lost

  @impl true
  def run_batch(%{run: run}, cursor, 100) do
    with %Approval{} = a <- Approval.latest(run.id),
         {:ok, operations} <- settings(),
         true <- a.input_digest == Definition.digest({run.id, operations}),
         {:ok, count, entries, next_cursor} <- CategoryBackfill.batch(operations, 100, a, cursor),
         :ok <- advance(a, entries) do
      finish(count, next_cursor)
    else
      false -> {:error, :ineligible}
      nil -> {:error, :ineligible}
      error -> error
    end
  end

  defp advance(a, entries) do
    q =
      from f in @fence,
        where: f.approval_id == ^a.id and f.journal_revision == f.expected_revision + ^entries

    case Repo.update_all(q, inc: [expected_revision: entries]) do
      {1, _} -> :ok
      _ -> {:error, :journal_changed}
    end
  end

  defp finish(0, :done) do
    if Maintenance.balanced?() do
      release()
      {:done, 0}
    else
      {:error, :drift}
    end
  end

  defp finish(count, next_cursor), do: {:continue, next_cursor, count}
end
