defmodule GoodBase.DataMigration.Runner do
  @moduledoc """
  Plans release phases and executes one fenced batch per worker delivery.
  Background, manual and cleanup work is only planned by run_phase/2.
  Approval.verify(run, definition) must return :ok under the run lock for
  every manual or cleanup batch, including retries.
  """
  import Ecto.Query, only: [from: 2]

  alias GoodBase.DataMigration.{
    Approval,
    Catalog,
    Context,
    Definition,
    Deployment,
    PluginSource,
    Run,
    Store
  }

  alias GoodBase.Plugins
  alias GoodBase.Repo
  @definitions "data_migration_definitions"

  defp plan, do: PluginSource.build!(Plugins.Deployment.catalog!())

  @doc "Check packaged checksums and unfinished work before release admission."
  @spec preflight() :: :ok | {:error, atom()}
  def preflight, do: history(plan().definitions)

  defp history(defs) do
    stored = Repo.all(from d in @definitions, select: map(d, [:owner, :version, :checksum]))
    pending = pending_history(defs)
    Catalog.validate_history!(defs, stored, pending)
  rescue
    ArgumentError -> {:error, :invalid_history}
  end

  defp pending_history(defs) do
    rows =
      Repo.all(
        from r in Run,
          join: d in @definitions,
          on: r.definition_id == d.id,
          where: r.status not in [:completed, :retired],
          select: {
            d.owner,
            d.version,
            r.status,
            r.attempts,
            r.cursor,
            r.progress,
            fragment(
              "EXISTS (SELECT 1 FROM data_migration_approvals a WHERE a.run_id = ?) OR EXISTS (SELECT 1 FROM data_migration_effects e WHERE e.run_id = ?)",
              r.id,
              r.id
            )
          }
      )

    for row <- rows, not superseded_unstarted_manual?(row, defs), uniq: true do
      {elem(row, 0), elem(row, 1)}
    end
  end

  defp superseded_unstarted_manual?(
         {owner, version, :pending, 0, nil, 0, false},
         defs
       ) do
    Enum.any?(defs, &(&1.owner == owner and &1.version > version and &1.trigger == :manual))
  end

  defp superseded_unstarted_manual?(_, _), do: false

  @doc "Drain required release work or register asynchronous runs."
  @spec run_phase(atom(), map()) :: {:ok | :retry | :error, map()}
  def run_phase(phase, intent) do
    p = plan()

    with :ok <- check(p, intent),
         :ok <- history(p.definitions),
         {:ok, _} <- Repo.transact(fn -> Store.verify_deploy(intent) end) do
      outcomes = for d <- p.definitions, d.phase == phase, do: execute(d, intent, p)
      report(phase, outcomes)
    else
      {:error, code} -> report(phase, [{:error, code}])
    end
  end

  defp check(%{digest: digest}, %{plan_digest: digest}), do: :ok
  defp check(_, _), do: {:error, :plan_mismatch}

  defp execute(d, i, p) do
    with {:ok, r} <- Store.ensure_run(d, i), do: dispatch_run(r, d, i, p)
  end

  defp dispatch_run(%{status: status}, _, _, _) when status in [:completed, :retired],
    do: :completed

  defp dispatch_run(_, d, _, _) when d.phase in [:background, :cleanup] or d.trigger == :manual,
    do: :pending

  defp dispatch_run(
         %{status: :failed, id: id},
         %{policy: :per_release, mode: :reconcile} = d,
         i,
         p
       ) do
    with {:ok, _} <- Store.reopen_failed(id, i), do: drain(id, d, i, p)
  end

  defp dispatch_run(%{id: id}, d, i, p), do: drain(id, d, i, p)

  defp drain(id, d, i, p) do
    case batch(id, d, i, p, :release) do
      {:ok, %{status: :pending}} -> drain(id, d, i, p)
      {:ok, %{status: :completed}} -> :completed
      {:ok, %{status: :retry}} -> {:retry, :retry}
      {:ok, r} -> {:error, r.status}
      {:error, code} when code in [:busy, :dependency_retry] -> {:retry, code}
      error -> error
    end
  end

  defp report(phase, results) do
    failures = for {_, code} <- results, do: code

    tag =
      cond do
        Enum.any?(results, &match?({:error, _}, &1)) -> :error
        failures != [] -> :retry
        true -> :ok
      end

    {tag,
     %{
       phase: phase,
       status: tag,
       completed: Enum.count(results, &(&1 == :completed)),
       pending: Enum.count(results, &(&1 == :pending)),
       failures: failures
     }}
  end

  @doc "Execute one batch from the locally packaged plan."
  @spec step(binary(), term()) :: Store.result(Run.t())
  def step(id, worker) do
    p = plan()

    row =
      Repo.one(
        from r in Run,
          join: d in @definitions,
          on: d.id == r.definition_id,
          join: i in Deployment,
          on: i.id == r.deployment_id,
          where: r.id == ^id,
          select: {i, d.owner, d.version, d.checksum, r.desired_digest}
      )

    with {i, o, v, h, digest} <- row,
         :ok <- check(p, i),
         %Definition{} = d <-
           Enum.find(
             p.definitions,
             &(&1.owner == o and &1.version == v and &1.checksum == h and
                 &1.desired_digest == digest)
           ) do
      batch(id, d, i, p, worker)
    else
      nil -> {:error, :missing_provider}
      error -> error
    end
  end

  defp batch(id, d, i, p, worker) do
    with :ok <- dependencies(d, i, p) do
      case claim(id, d, i, worker) do
        {:ok, {:failed, run}} ->
          {:ok, run}

        {:ok, c} ->
          ctx = %Context{run: c.run, claim: c, definition: d, intent: i}
          perform(ctx)

        error ->
          error
      end
    end
  end

  defp dependencies(d, i, p) do
    Enum.reduce_while(d.dependencies, :ok, fn key, _ ->
      dep = Enum.find(p.definitions, &({&1.owner, &1.version} == key))

      case Store.ensure_run(dep, i) do
        {:ok, %{status: status}} when status in [:completed, :retired] ->
          {:cont, :ok}

        {:ok, %{status: status}} when status in [:retry, :running] ->
          {:halt, {:error, :dependency_retry}}

        _ ->
          {:halt, {:error, :dependency_blocked}}
      end
    end)
  end

  defp claim(id, d, i, worker) do
    Repo.transact(fn ->
      with {:ok, c} <- Store.claim(id, worker, i), do: verify_claim(c, d)
    end)
  end

  defp verify_claim(c, d) do
    case eligible(c.run, d) do
      :ok ->
        {:ok, c}

      {:error, {:precondition_failed, code}} ->
        with {:ok, failed} <- Store.checkpoint(c, {:error, code}), do: {:ok, {:failed, failed}}

      error ->
        error
    end
  end

  defp eligible(r, d) when d.trigger == :manual or d.phase == :cleanup do
    Approval.check(r, d)
  end

  defp eligible(_, _), do: :ok

  defp perform(ctx) do
    case invoke(ctx) do
      {:error, {:batch, result}} -> failure(ctx, result)
      other -> other
    end
  rescue
    _ -> failure(ctx, {:retry, :batch_failed})
  catch
    :exit, _ -> failure(ctx, {:retry, :interrupted})
  end

  defp failure(ctx, {:retry, code}) do
    n = ctx.run.attempts

    if n + 1 >= ctx.definition.attempt_limit,
      do: exhausted(ctx, code),
      else: Store.checkpoint(ctx.claim, {:retry, code, Integer.pow(2, min(n, 10))})
  end

  defp failure(ctx, result), do: Store.checkpoint(ctx.claim, result)

  defp exhausted(ctx, code) do
    case sending_id(ctx) do
      nil -> Store.checkpoint(ctx.claim, {:error, code})
      id -> Store.park_effect(ctx.claim, id, :unknown_delivery)
    end
  end

  defp invoke(%{definition: %{mode: :database}} = ctx) do
    Repo.transact(
      fn ->
        Context.with_claim(ctx, &database_batch(ctx, &1))
      end,
      timeout: 30_000
    )
  end

  defp invoke(%{definition: %{mode: :reconcile}} = ctx), do: finish(ctx, callback(ctx))

  defp invoke(ctx) do
    case sending_id(ctx) do
      nil -> prepare(ctx)
      id -> deliver(ctx, %{state: :sending, id: id})
    end
  end

  defp database_batch(ctx, run) do
    case eligible(run, ctx.definition) do
      :ok ->
        started = System.monotonic_time(:millisecond)
        result = callback(ctx)

        if System.monotonic_time(:millisecond) - started >= 30_000,
          do: {:error, {:batch, {:retry, :timeout}}},
          else: finish(ctx, result)

      {:error, {:precondition_failed, code}} ->
        {:error, {:batch, {:error, code}}}

      error ->
        error
    end
  end

  defp sending_id(ctx) do
    Repo.one(
      from e in "data_migration_effects",
        where: e.run_id == ^Ecto.UUID.dump!(ctx.run.id) and e.state == "sending",
        select: e.id
    )
  end

  defp prepare(ctx) do
    case ctx.definition.module.prepare_effect(ctx, Run.cursor(ctx.run)) do
      :done ->
        finish(ctx, {:done, 0})

      {:ready, key} ->
        with {:ok, e} <- Store.prepare_effect(ctx.claim, key), do: deliver(ctx, e)
    end
  end

  defp callback(ctx),
    do: ctx.definition.module.run_batch(ctx, Run.cursor(ctx.run), ctx.definition.batch_size)

  defp finish(ctx, result) do
    case Definition.validate_batch!(result, Run.cursor(ctx.run), ctx.definition.batch_size) do
      {tag, _} when tag in [:error, :retry] -> {:error, {:batch, result}}
      valid -> Store.checkpoint(ctx.claim, valid)
    end
  rescue
    ArgumentError -> {:error, {:batch, {:error, :invalid_batch}}}
  end

  defp deliver(ctx, %{state: :prepared, id: id}) do
    with {:ok, _} <- Store.mark_sending(ctx.claim, id),
         do: outcome(ctx, id, ctx.definition.module.send_effect(ctx, id))
  end

  defp deliver(ctx, %{state: :sending, id: id}) do
    case ctx.definition.module.lookup_effect(ctx, id) do
      :not_sent when ctx.definition.delivery == :lookup ->
        if Store.previous_sender_returned?(id),
          do: outcome(ctx, id, :not_sent),
          else: Store.park_effect(ctx.claim, id, :unknown_delivery)

      result ->
        outcome(ctx, id, result)
    end
  end

  defp deliver(_, _), do: {:error, {:batch, {:error, :effect_conflict}}}

  defp outcome(ctx, id, {:confirmed, cursor, n}) do
    Context.with_claim(ctx, fn _ ->
      with {:ok, _} <- Store.confirm_effect(ctx.claim, id, :confirmed),
           do: finish(ctx, {:continue, cursor, n})
    end)
  end

  defp outcome(ctx, id, :not_sent) do
    with {:ok, _} <- Store.confirm_effect(ctx.claim, id, :not_sent),
         do: {:error, {:batch, {:retry, :not_sent}}}
  end

  defp outcome(ctx, id, {:retry, _} = result) do
    if ctx.run.attempts + 1 >= ctx.definition.attempt_limit,
      do: Store.park_effect(ctx.claim, id, :unknown_delivery),
      else: {:error, {:batch, result}}
  end

  defp outcome(ctx, id, _), do: Store.park_effect(ctx.claim, id, :unknown_delivery)
end
