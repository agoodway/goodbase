defmodule GoodBase.DataMigration.Store do
  @moduledoc """
  Transactional migration ledger. Call begin_deploy only after the release guard
  verifies the coordinator and packaged artifact. Lock order is environment,
  definition (when planning), run, effect. Claim tokens are scoped to a run.
  """
  import Ecto.Query, only: [from: 2]
  alias GoodBase.DataMigration.{Deployment, Event, Run}
  alias GoodBase.Repo

  @type result(a) :: {:ok, a} | {:error, atom()}
  @type claim :: %{run_id: binary(), token: integer(), generation: integer(), run: Run.t()}
  @lease_seconds 60
  @effects "data_migration_effects"

  @doc "Admit a verified intent in generation order. Exact retries return the original record."
  @spec begin_deploy(map()) :: result(Deployment.t())
  def begin_deploy(intent) do
    if Deployment.valid?(intent),
      do: Repo.transact(fn -> Deployment.admit(intent) end),
      else: {:error, :invalid_intent}
  end

  @doc "Register a definition and plan its execution under the current deployment."
  @spec ensure_run(map(), map()) :: result(Run.t())
  def ensure_run(definition, intent) do
    Repo.transact(fn ->
      with {:ok, deployment} <- verify_deploy(intent),
           {:ok, id} <- definition_id(definition),
           {:ok, attrs} <- execution(definition, id, deployment) do
        ensure_execution(id, deployment, attrs)
      end
    end)
  end

  @doc "Check the entire intent under the current transaction's generation fence."
  @spec verify_deploy(map()) :: result(Deployment.t())
  def verify_deploy(intent) do
    with true <- Deployment.valid?(intent),
         :ok <- Deployment.lock(intent.environment, :read),
         %Deployment{} = current <- Deployment.current(intent.environment),
         true <- Deployment.identity(current) == Deployment.identity(intent) do
      {:ok, current}
    else
      _ -> {:error, :stale_deployment}
    end
  end

  defp definition_id(d) do
    attrs = %{
      owner: d.owner,
      version: d.version,
      checksum: d.checksum,
      policy: to_string(d.policy),
      phase: to_string(Map.get(d, :phase, :background))
    }

    Repo.insert_all("data_migration_definitions", [attrs], on_conflict: :nothing)

    row =
      Repo.one!(
        from x in "data_migration_definitions",
          where: x.owner == ^d.owner and x.version == ^d.version,
          lock: "FOR UPDATE",
          select: map(x, [:id, :checksum, :policy, :phase])
      )

    if Map.delete(row, :id) == Map.take(attrs, [:checksum, :policy, :phase]) do
      {:ok, row.id}
    else
      if d.policy == :per_release and row.policy == "per_release" and row.phase == attrs.phase do
        {1, _} =
          Repo.update_all(
            from(x in "data_migration_definitions", where: x.id == ^row.id),
            set: [checksum: attrs.checksum]
          )

        {:ok, row.id}
      else
        {:error, :checksum_drift}
      end
    end
  end

  defp execution(%{policy: :once}, _, _), do: {:ok, %{execution_key: "once"}}

  defp execution(%{policy: :per_release}, _, deployment),
    do: {:ok, %{execution_key: "release:" <> deployment.deployment_id}}

  defp execution(%{policy: :on_change, desired_digest: digest}, id, _)
       when is_binary(digest) and digest != "" do
    last =
      Repo.one(
        from r in Run,
          where: r.definition_id == ^id,
          order_by: [desc: r.desired_revision],
          limit: 1
      )

    rev =
      case last do
        nil -> 1
        %{desired_digest: ^digest} -> last.desired_revision
        _ -> last.desired_revision + 1
      end

    {:ok, %{execution_key: "change:#{rev}", desired_digest: digest, desired_revision: rev}}
  end

  defp execution(_, _, _), do: {:error, :invalid_execution}

  defp ensure_execution(id, deployment, attrs) do
    case Repo.one(
           from r in Run,
             where: r.definition_id == ^id and r.execution_key == ^attrs.execution_key,
             lock: "FOR UPDATE"
         ) do
      nil ->
        run =
          struct!(%Run{definition_id: id, deployment_id: deployment.id, status: :pending}, attrs)

        record(Repo.insert!(run), :created, nil)

      %Run{} = r when r.deployment_id == deployment.id or r.status in [:completed, :retired] ->
        {:ok, r}

      r ->
        rebind(r, deployment)
    end
  end

  defp rebind(r, deployment) do
    previous = Repo.get!(Deployment, r.deployment_id)

    if previous.environment == deployment.environment do
      status = if r.status == :running, do: :pending, else: r.status

      update(
        r,
        %{deployment_id: deployment.id, status: status, lease_expires_at: nil},
        :rebound
      )
    else
      {:error, :environment_conflict}
    end
  end

  @doc "Reopen a failed per-release reconciliation run on explicit postdeploy resume."
  @spec reopen_failed(binary(), map()) :: result(Run.t())
  def reopen_failed(id, expected) do
    locked(id, fn r, d, _ ->
      with :ok <- expected_deployment(expected, d),
           :failed <- r.status do
        update(
          r,
          %{status: :pending, attempts: 0, error_code: nil, lease_expires_at: nil},
          :retry
        )
      else
        {:error, _} = error -> error
        _ -> {:ok, r}
      end
    end)
  end

  @doc "Whether the previous sender returned cleanly before its lease ended."
  @spec previous_sender_returned?(binary()) :: boolean()
  def previous_sender_returned?(effect_id) do
    Repo.exists?(
      from e in @effects,
        where: e.id == ^effect_id and e.evidence == "sender_returned"
    )
  end

  @doc "Claim a runnable batch for the current generation. Worker labels are never persisted."
  @spec claim(binary(), term()) :: result(claim())
  def claim(id, worker), do: claim(id, worker, :current)

  @doc "Release commands must supply the expected intent even if the run was already planned."
  @spec claim(binary(), term(), map() | :current) :: result(claim())
  def claim(id, _worker, expected) do
    locked(id, fn r, d, now ->
      with :ok <- expected_deployment(expected, d),
           :ok <- runnable(r, now),
           {:ok, run} <-
             update(
               r,
               %{
                 status: :running,
                 token: r.token + 1,
                 lease_expires_at: DateTime.add(now, @lease_seconds),
                 next_retry_at: nil
               },
               :claimed
             ) do
        {:ok, %{run_id: run.id, token: run.token, generation: d.generation, run: run}}
      end
    end)
  end

  defp expected_deployment(:current, _), do: :ok

  defp expected_deployment(expected, d) do
    if Deployment.valid?(expected) and Deployment.identity(expected) == Deployment.identity(d),
      do: :ok,
      else: {:error, :stale_deployment}
  end

  defp runnable(%{status: :pending}, _), do: :ok
  defp runnable(%{status: :running, lease_expires_at: expiry}, now), do: due(expiry, now)
  defp runnable(%{status: :retry, next_retry_at: retry}, now), do: due(retry, now)
  defp runnable(r, _), do: {:error, r.status}
  defp due(time, now), do: if(DateTime.after?(time, now), do: {:error, :busy}, else: :ok)

  @doc "Run a tagged transaction callback after locking and verifying the claim. Checkpoint inside it."
  @spec with_claim(claim(), (Run.t() -> result(a))) :: result(a) when a: var
  def with_claim(c, fun) do
    locked(c.run_id, fn r, d, now ->
      if r.status == :running and r.token == c.token and d.generation == c.generation and
           DateTime.after?(r.lease_expires_at, now) do
        fun.(r)
      else
        {:error, :stale_claim}
      end
    end)
  end

  @doc "Extend the lease under the current claim before starting a bounded local mutation."
  @spec renew(claim(), (Run.t() -> result(a))) :: result(a) when a: var
  def renew(c, fun) do
    with_claim(c, fn r ->
      fresh =
        Repo.update!(
          Ecto.Changeset.change(r, lease_expires_at: DateTime.add(now(), @lease_seconds))
        )

      fun.(fresh)
    end)
  end

  defp locked(id, fun) do
    Repo.transact(fn ->
      env =
        Repo.one(
          from r in Run,
            join: d in Deployment,
            on: d.id == r.deployment_id,
            where: r.id == ^id,
            select: d.environment
        )

      lock_environment(env, id, fun)
    end)
  end

  defp lock_environment(nil, _, _), do: {:error, :not_found}

  defp lock_environment(env, id, fun) do
    Deployment.lock(env, :read)
    d = Deployment.current(env)
    r = Repo.one!(from r in Run, where: r.id == ^id, lock: "FOR UPDATE")
    if r.deployment_id == d.id, do: fun.(r, d, now()), else: {:error, :stale_deployment}
  end

  @doc "Commit progress or failure under a valid lease. Retry delays are in seconds."
  @spec checkpoint(claim(), tuple()) :: result(Run.t())
  def checkpoint(c, result) do
    with_claim(c, fn r ->
      with {:ok, attrs} <- outcome(r, result), :ok <- resolved(r, attrs.status) do
        record_sender_return(r, attrs.status)
        update(r, Map.put(attrs, :lease_expires_at, nil), :checkpoint)
      end
    end)
  end

  defp record_sender_return(r, :retry) do
    Repo.update_all(
      from(e in "data_migration_effects",
        where:
          e.run_id == ^Ecto.UUID.dump!(r.id) and e.state == "sending" and
            e.owner_token == ^r.token
      ),
      set: [evidence: "sender_returned"]
    )
  end

  defp record_sender_return(_, _), do: :ok

  defp resolved(r, status) when status in [:completed, :pending] do
    if unresolved?(r), do: {:error, :unresolved_effect}, else: :ok
  end

  defp resolved(_, _), do: :ok

  defp outcome(r, {:continue, cursor, n}) when is_integer(n) and n >= 0 do
    {:ok,
     %{
       status: :pending,
       cursor: %{"value" => cursor},
       progress: r.progress + n,
       attempts: 0,
       error_code: nil
     }}
  end

  defp outcome(r, {:done, n}) when is_integer(n) and n >= 0,
    do: {:ok, %{status: :completed, progress: r.progress + n, error_code: nil}}

  defp outcome(r, {:retry, code}), do: outcome(r, {:retry, code, 1})

  defp outcome(r, {:retry, code, seconds}) when is_integer(seconds) and seconds >= 0 do
    {:ok,
     %{
       status: :retry,
       attempts: r.attempts + 1,
       error_code: safe(code),
       next_retry_at: DateTime.add(now(), seconds)
     }}
  end

  defp outcome(r, {:error, code}),
    do: {:ok, %{status: :failed, attempts: r.attempts + 1, error_code: safe(code)}}

  defp outcome(_, _), do: {:error, :invalid_result}

  @doc "Apply an authenticated operator command if the reviewed revision is still current."
  @spec transition(binary(), integer(), atom(), binary()) :: result(Run.t())
  def transition(id, revision, action, actor) do
    locked(id, fn r, _, _ ->
      with true <- r.revision == revision,
           {:ok, actor_id} <- Ecto.UUID.cast(actor),
           {:ok, attrs} <- change(r.status, action) do
        update(
          r,
          Map.merge(attrs, %{lease_expires_at: nil, next_retry_at: nil}),
          action,
          actor_id
        )
      else
        false -> {:error, :stale_revision}
        :error -> {:error, :invalid_actor}
        error -> error
      end
    end)
  end

  defp change(status, :pause) when status in [:running, :pending, :retry],
    do: {:ok, %{status: :paused}}

  defp change(:paused, :resume), do: {:ok, %{status: :pending}}

  defp change(status, :retry) when status in [:failed, :retry],
    do: {:ok, %{status: :pending, attempts: 0, error_code: nil}}

  defp change(_, _), do: {:error, :invalid_transition}

  defp update(r, attrs, action, actor \\ nil) do
    changes = Map.merge(attrs, %{updated_at: now(), revision: r.revision + 1})
    r |> Ecto.Changeset.change(changes) |> Repo.update!() |> record(action, actor)
  end

  defp record(r, action, actor) do
    Repo.insert!(%Event{
      run_id: r.id,
      deployment_id: r.deployment_id,
      revision: r.revision,
      action: to_string(action),
      actor_id: actor,
      status: to_string(r.status),
      error_code: r.error_code
    })

    {:ok, r}
  end

  defp now do
    %{rows: [[time]]} = Repo.query!("SELECT clock_timestamp()")
    time
  end

  defp safe(code) when is_atom(code) and not is_nil(code) do
    name = Atom.to_string(code)
    if Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, name), do: name, else: "migration_error"
  end

  defp safe(_), do: "migration_error"

  @doc "Persist a stable effect ID or recover its existing state without authorizing delivery."
  @spec prepare_effect(claim(), binary()) :: result(map())
  def prepare_effect(c, key) when is_binary(key) and byte_size(key) > 0 do
    with_claim(c, fn r ->
      stable = :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)

      case effect(r, :stable_key, stable) do
        nil -> prepare(r, stable)
        e -> {:ok, e}
      end
    end)
  end

  defp prepare(r, stable) do
    if unresolved?(r) do
      {:error, :effect_conflict}
    else
      id = Ecto.UUID.generate()

      Repo.insert_all(@effects, [
        %{
          id: id,
          run_id: Ecto.UUID.dump!(r.id),
          stable_key: stable,
          owner_token: r.token,
          state: "prepared"
        }
      ])

      {:ok, effect(r, :id, id)}
    end
  end

  defp unresolved?(r) do
    Repo.exists?(
      from e in @effects, where: e.run_id == ^Ecto.UUID.dump!(r.id) and e.state != "confirmed"
    )
  end

  @doc "Reserve one send attempt. Commit this transaction before provider dispatch."
  @spec mark_sending(claim(), binary()) :: result(map())
  def mark_sending(c, id) do
    with_claim(c, fn r ->
      case effect(r, :id, id) do
        %{state: :prepared} = e ->
          write_effect(r, id, "sending", %{attempt: e.attempt + 1, evidence: nil})

        _ ->
          {:error, :effect_conflict}
      end
    end)
  end

  @doc "Only proven non-delivery permits another send. Confirm and checkpoint in one outer transaction."
  @spec confirm_effect(claim(), binary(), atom()) :: result(map())
  def confirm_effect(c, id, evidence) when evidence in [:confirmed, :not_sent] do
    with_claim(c, fn r ->
      case effect(r, :id, id) do
        %{state: :sending} ->
          state = %{confirmed: "confirmed", not_sent: "prepared"}[evidence]
          write_effect(r, id, state, %{evidence: Atom.to_string(evidence)})

        _ ->
          {:error, :effect_conflict}
      end
    end)
  end

  @doc "Block automated delivery and atomically park the run for review."
  @spec park_effect(claim(), binary(), term()) :: result(Run.t())
  def park_effect(c, id, code) do
    with_claim(c, fn r ->
      case effect(r, :id, id) do
        %{state: :sending} ->
          {:ok, _} = write_effect(r, id, "needs_review", %{evidence: safe(code)})

          update(
            r,
            %{status: :needs_review, error_code: safe(code), lease_expires_at: nil},
            :parked
          )

        _ ->
          {:error, :effect_conflict}
      end
    end)
  end

  defp write_effect(r, id, state, attrs) do
    values = Map.merge(attrs, %{state: state, owner_token: r.token, updated_at: now()})

    {1, _} =
      Repo.update_all(
        from(e in @effects, where: e.id == ^id and e.run_id == ^Ecto.UUID.dump!(r.id)),
        set: Map.to_list(values)
      )

    {:ok, effect(r, :id, id)}
  end

  defp effect(r, key, value) do
    row =
      Repo.one(
        from e in @effects,
          where: e.run_id == ^Ecto.UUID.dump!(r.id) and field(e, ^key) == ^value,
          select: map(e, [:id, :owner_token, :attempt, :state, :evidence])
      )

    if row,
      do: %{
        row
        | state:
            Map.fetch!(
              %{
                "prepared" => :prepared,
                "sending" => :sending,
                "confirmed" => :confirmed,
                "needs_review" => :needs_review
              },
              row.state
            )
      }
  end
end
