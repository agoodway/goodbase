defmodule GoodBase.DataMigration.Operations do
  @moduledoc """
  Installation administrator interface. Use the revision from get/2 with
  :pause, :resume, :retry, {:approve, review}, :revoke,
  {:resolve, effect_id, :confirmed | :not_sent, evidence} or {:retire, evidence}.
  Add confirm_cleanup: true to the reviewed map after separate confirmation.
  Evidence is retained only as a digest. Keep the original in the incident record.
  """
  import Ecto.Query
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.{Audit, Plugins, Repo}

  alias GoodBase.DataMigration.{
    Approval,
    Definition,
    Deployment,
    Dispatcher,
    Event,
    PluginSource,
    Run,
    Store
  }

  @effects "data_migration_effects"
  @fields ~w(id revision status attempts progress total inserted_at updated_at next_retry_at)a
  @terminal [:completed, :retired]

  @doc "Read a page of 25 runs, optionally filtered by owner, phase, release or status."
  @spec list(term(), map(), pos_integer()) :: Store.result([map()])
  def list(scope, filters, page) do
    admin(scope, fn -> {:ok, status(filters, page)} end)
  end

  @doc "Redacted release CLI status, no authorization or mutation capabilities."
  @spec status(map(), pos_integer()) :: [map()]
  def status(filters \\ %{}, page \\ 1) when page in 1..1_000_000 do
    rows()
    |> filter(filters)
    |> order_by([r], desc: r.updated_at, desc: r.id)
    |> limit(25)
    |> offset(^((page - 1) * 25))
    |> Repo.all()
  end

  defp rows do
    from r in Run,
      join: d in "data_migration_definitions",
      on: d.id == r.definition_id,
      join: i in Deployment,
      on: i.id == r.deployment_id,
      select:
        merge(map(r, @fields), %{
          owner: d.owner,
          version: d.version,
          phase: d.phase,
          release: i.deployment_id,
          environment: i.environment
        })
  end

  defp filter(query, filters) do
    Enum.reduce(filters, query, fn
      {_, nil}, q -> q
      {:owner, v}, q -> where(q, [_, d], d.owner == ^v)
      {:phase, v}, q -> where(q, [_, d], d.phase == ^to_string(v))
      {:release, v}, q -> where(q, [_, _, i], i.deployment_id == ^v)
      {:status, v}, q -> where(q, [r], fragment("?::text = ?", r.status, ^to_string(v)))
      _, q -> where(q, false)
    end)
  end

  @doc "Load safe details and review inputs from the currently packaged provider."
  @spec get(term(), binary()) :: Store.result(map())
  def get(scope, id) do
    admin(scope, fn ->
      with {:ok, id} <- uuid(id), %Run{} = r <- Repo.get(Run, id) do
        {:ok, detail(r, definition(r, plan()))}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp detail(r, d) do
    row = Repo.one!(where(rows(), [x], x.id == ^r.id))

    history =
      Repo.all(
        from e in Event,
          where: e.run_id == ^r.id,
          order_by: [desc: e.revision],
          limit: 20,
          select: map(e, [:action, :revision, :status, :actor_id, :inserted_at])
      )

    effect = Repo.one(from e in pending(r), select: map(e, [:id, :state, :attempt]))
    a = Approval.latest(r.id)

    review =
      case Approval.review(r, d) do
        {:ok, inputs} -> inputs
        _ -> nil
      end

    Map.merge(row, %{
      diagnostic: diagnostic(r.error_code),
      history: history,
      effect: effect,
      approval:
        a && Map.take(a, [:revision, :actor_id, :approved_at, :expires_at, :revoked_at, :action]),
      review: review,
      actions:
        actions(r, review, a, effect, Deployment.current(row.environment).id != r.deployment_id)
    })
  end

  defp diagnostic("drift"), do: "Journal verification failed."
  defp diagnostic("journal_changed"), do: "The journal changed during the backfill."
  defp diagnostic("fence_lost"), do: "The installation pause or spending fence was lost."
  defp diagnostic("missing_mapping"), do: "Review the operation mappings."
  defp diagnostic("conflicting_allocation"), do: "Review conflicting allocations."
  defp diagnostic("plugin_sync_failed"), do: "Check plugin activation and projection conflicts."
  defp diagnostic("unknown_delivery"), do: "Confirm delivery with the provider before resolution."
  defp diagnostic(_), do: nil

  defp actions(%{status: status}, _, _, _, _) when status in @terminal, do: []

  defp actions(_, _, %{revoked_at: nil}, _, true), do: [:revoke]
  defp actions(_, _, _, nil, true), do: [:retire]
  defp actions(_, _, _, %{state: "prepared"}, true), do: [:retire]
  defp actions(_, _, _, _, true), do: []

  defp actions(r, review, a, effect, false) do
    active = match?(%{revoked_at: nil}, a)

    for {action, true} <- [
          pause: r.status in [:pending, :retry, :running],
          resume: r.status == :paused,
          retry: r.status in [:retry, :failed],
          resolve: r.status == :needs_review,
          approve:
            not active and not is_nil(review) and r.status in [:pending, :paused, :retry, :failed],
          revoke: active,
          retire:
            not active and (is_nil(effect) or effect.state == "prepared") and r.status != :running
        ],
        do: action
  end

  defp pending(r),
    do:
      from(e in @effects,
        where: e.run_id == ^Ecto.UUID.dump!(r.id) and e.state not in ["confirmed", "cancelled"]
      )

  @doc "Apply an operator decision under live authority, generation and run locks."
  @spec command(term(), binary(), pos_integer(), term()) :: Store.result(map())
  def command(scope, id, revision, action) do
    result = authorized_command(scope, id, revision, action)

    case result do
      {:ok, %Approval{run_id: run_id}} -> Dispatcher.reschedule(run_id)
      {:ok, %{status: :pending, id: run_id}} -> Dispatcher.reschedule(run_id)
      _ -> :ok
    end

    result
  end

  defp authorized_command(scope, id, revision, action) do
    admin(scope, fn ->
      with {:ok, id} <- uuid(id),
           {:ok, i} <- deployment(id),
           {:ok, _} <- verify_command(i, action),
           %Run{} = r <- Repo.one(from x in Run, where: x.id == ^id, lock: "FOR UPDATE"),
           true <- r.revision == revision and r.deployment_id == i.id do
        perform(scope, r, i, action)
      else
        false -> {:error, :stale_revision}
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  defp verify_command(i, {:retire, _}), do: lock_environment(i)
  defp verify_command(i, :revoke), do: lock_environment(i)
  defp verify_command(i, _), do: Store.verify_deploy(i)

  defp lock_environment(i) do
    Deployment.lock(i.environment, :read)
    {:ok, i}
  end

  defp uuid(id) do
    case Ecto.UUID.cast(id) do
      :error -> {:error, :not_found}
      ok -> ok
    end
  end

  defp admin(scope, fun) do
    if Scope.superadmin?(scope) and is_nil(scope.admin_api_key) do
      Repo.transact(fn -> authorized(scope.user.id, fun) end)
    else
      {:error, :forbidden}
    end
  end

  defp authorized(id, fun) do
    if Repo.one(from u in User, where: u.id == ^id, select: u.superadmin, lock: "FOR SHARE"),
      do: fun.(),
      else: {:error, :forbidden}
  end

  defp deployment(id) do
    case Repo.one(
           from r in Run,
             join: i in Deployment,
             on: i.id == r.deployment_id,
             where: r.id == ^id,
             select: i
         ) do
      nil -> {:error, :not_found}
      i -> {:ok, i}
    end
  end

  defp plan, do: PluginSource.build!(Plugins.Deployment.catalog!())

  defp definition(r, p) do
    {owner, version, checksum} =
      Repo.one!(
        from x in "data_migration_definitions",
          where: x.id == ^r.definition_id,
          select: {x.owner, x.version, x.checksum}
      )

    Enum.find(
      p.definitions,
      &(&1.owner == owner and &1.version == version and &1.checksum == checksum and
          &1.desired_digest == r.desired_digest)
    )
  end

  defp perform(scope, r, i, action) do
    p = plan()
    d = definition(r, p)
    context = %{actor: scope.user.id, definition: d, plan: p, deployment: i}

    with {:ok, next} <- change(r, context, action) do
      event = Repo.get_by!(Event, run_id: r.id, revision: next.revision)

      Audit.log(scope, "data_migration." <> event.action, {"data_migration", r.id},
        metadata: %{"revision" => next.revision}
      )

      if match?({:authorize, _, _}, action),
        do: {:ok, Approval.latest(r.id)},
        else: {:ok, detail(next, d)}
    end
  end

  defp change(%{status: status}, _, _) when status in @terminal, do: {:error, :invalid_transition}

  defp change(r, c, action) when action in [:pause, :retry, :resume],
    do: Store.transition(r.id, r.revision, action, c.actor)

  defp change(r, c, {:approve, inputs}),
    do: change(r, c, {:authorize, Approval.action(c.definition), inputs})

  defp change(r, %{definition: d, plan: p, deployment: i} = c, {:authorize, action, inputs})
       when not is_nil(d) and p.digest == i.plan_digest do
    attrs =
      if r.status == :failed, do: %{status: :pending, attempts: 0, error_code: nil}, else: %{}

    with {:ok, _} <- grant(r, c, action, inputs),
         do: record(r, c, :approve, attrs)
  end

  defp change(r, c, :revoke) do
    with :ok <- revoke(r, c.definition),
         do:
           record(
             r,
             c,
             :revoke,
             if(r.status == :running, do: %{status: :paused, lease_expires_at: nil}, else: %{})
           )
  end

  defp change(%{status: :needs_review} = r, c, {:resolve, id, result, evidence})
       when result in [:confirmed, :not_sent] and is_binary(id) do
    with {:ok, digest} <- evidence_digest(evidence),
         {:ok, attrs} <- resolution(r, c.definition, id, result) do
      q = from e in pending(r), where: e.id == ^id and e.state == "needs_review"
      state = if result == :confirmed, do: "confirmed", else: "prepared"

      case Repo.update_all(q, set: [state: state, evidence: digest, updated_at: Approval.now()]) do
        {1, _} -> record(r, c, result, Map.put(attrs, :error_code, nil), digest, id)
        _ -> {:error, :effect_conflict}
      end
    end
  end

  defp change(r, c, {:retire, evidence}) do
    with {:ok, digest} <- evidence_digest(evidence),
         false <-
           (r.status == :running and
              Deployment.current(c.deployment.environment).id == r.deployment_id) or
             Repo.exists?(from e in pending(r), where: e.state != "prepared") or
             match?(%{revoked_at: nil}, Approval.latest(r.id)) do
      Repo.update_all(pending(r),
        set: [state: "cancelled", evidence: digest, updated_at: Approval.now()]
      )

      record(
        r,
        c,
        :retire,
        %{status: :retired, next_retry_at: nil, lease_expires_at: nil},
        digest
      )
    else
      true -> {:error, :unresolved}
      error -> error
    end
  end

  defp change(_, _, _), do: {:error, :invalid_transition}

  defp resolution(_, _, _, :not_sent), do: {:ok, %{status: :pending, attempts: 0}}

  defp resolution(_, nil, _, :confirmed), do: {:error, :invalid_checkpoint}

  defp resolution(r, d, id, :confirmed) do
    if function_exported?(d.module, :confirmed_checkpoint, 2) do
      result = d.module.confirmed_checkpoint(r, id)

      case Definition.validate_batch!(result, Run.cursor(r), d.batch_size) do
        {:continue, cursor, n} ->
          {:ok,
           %{
             status: :pending,
             attempts: 0,
             cursor: %{"value" => cursor},
             progress: r.progress + n
           }}

        _ ->
          {:error, :invalid_checkpoint}
      end
    else
      if d.mode == :external,
        do: {:error, :invalid_checkpoint},
        else: {:ok, %{status: :paused, attempts: 0}}
    end
  rescue
    ArgumentError -> {:error, :invalid_checkpoint}
  end

  defp evidence_digest(value) when is_binary(value) and byte_size(value) in 1..4096 do
    if String.valid?(value) and String.trim(value) != "",
      do: {:ok, Definition.digest(value)},
      else: {:error, :invalid_evidence}
  end

  defp evidence_digest(_), do: {:error, :invalid_evidence}

  defp record(r, c, action, attrs, digest \\ nil, effect \\ nil) do
    next =
      Repo.update!(
        Ecto.Changeset.change(
          r,
          Map.merge(attrs, %{updated_at: Approval.now(), revision: r.revision + 1})
        )
      )

    Repo.insert_all("data_migration_events", [
      %{
        run_id: Ecto.UUID.dump!(r.id),
        deployment_id: r.deployment_id,
        revision: next.revision,
        action: to_string(action),
        actor_id: Ecto.UUID.dump!(c.actor),
        status: to_string(next.status),
        evidence_digest: digest,
        effect_id: effect
      }
    ])

    {:ok, next}
  end

  defp grant(r, c, requested, inputs) do
    d = c.definition

    with true <-
           requested != nil and requested == Approval.action(d) and
             r.status in [:pending, :paused, :failed, :retry],
         true <- is_map(inputs) and not active?(Approval.latest(r.id)),
         {:ok, reviewed} <- Approval.review(r, d),
         true <- Approval.bound_fields(inputs) == Approval.bound_fields(reviewed),
         :ok <- dependencies(d, c.deployment, c.plan.definitions),
         :ok <- confirm(requested, inputs) do
      time = Approval.now()
      approval = struct!(Approval, Approval.bound_fields(reviewed))

      a =
        Repo.insert!(%{
          approval
          | run_id: r.id,
            revision: r.revision + 1,
            actor_id: c.actor,
            action: to_string(requested),
            approved_at: time,
            expires_at: DateTime.add(time, 3600)
        })

      with :ok <- hook(d, r, a, :approval_granted), do: {:ok, a}
    else
      false -> {:error, :ineligible}
      error -> error
    end
  end

  defp active?(%{revoked_at: nil}), do: true
  defp active?(_), do: false
  defp confirm(:cleanup, %{confirm_cleanup: true}), do: :ok
  defp confirm(:cleanup, _), do: {:error, :confirmation_required}
  defp confirm(:manual, _), do: :ok

  defp dependencies(d, deploy, definitions) do
    Enum.reduce_while(d.dependencies, :ok, fn key, _ ->
      dep = Enum.find(definitions, &({&1.owner, &1.version} == key))

      case Store.ensure_run(dep, deploy) do
        {:ok, %{status: :completed}} -> {:cont, :ok}
        _ -> {:halt, {:error, :dependency_blocked}}
      end
    end)
  end

  defp revoke(r, d) do
    with %Approval{revoked_at: nil} = a <- Approval.latest(r.id),
         :ok <- hook(d, r, a, :approval_revoked) do
      Repo.update!(Ecto.Changeset.change(a, revoked_at: Approval.now()))
      :ok
    else
      _ -> {:error, :ineligible}
    end
  end

  defp hook(d, r, a, name) do
    cond do
      d && function_exported?(d.module, name, 2) -> apply(d.module, name, [r, a])
      a.financial -> {:error, :ineligible}
      true -> :ok
    end
  end
end
