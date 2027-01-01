defmodule GoodBase.Runtime.Production.Incidents do
  @moduledoc """
  Internal worker boundary for committed passive projections. No subscription,
  timers or public reads. Pass a validated policy, local boot identity, fresh
  account and ledger sources, and the mandatory transactional audit callback.
  The database pin is always locked here. The optional clock is for isolated tests.

  Keep the original terminal with the worker. Retry reserve with the same
  terminal or seal with the same id after an uncertain commit. A lost worker
  leaves a bounded pending claim for sweep, never a cross-boot reconstruction.

  Reservation fixes the stored projection. An authorized terminal with an
  :detail entry reserves prod-operation-v1, and every other terminal prod-v1.
  """
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Runtime.IncidentSink
  alias GoodBase.Runtime.Production.Access.Collection
  alias GoodBase.Runtime.Production.{Audit, Fields, Ledger, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.Incidents.{Budget, Evidence, Rules}
  alias GoodBase.Runtime.Production.Storage.{Incident, IncidentLink, PolicyPin, Quota}

  @type audit :: ([{Audit.event(), TenantGrant.grant(), binary()}] -> Audit.result())
  @type result ::
          {:ok, %{id: binary(), state: :pending | :sealed | :abandoned}} | {:error, atom()}
  @type t :: %{
          policy: Policy.t(),
          limits: map(),
          pin: Policy.pin(),
          runtime_id: binary(),
          sources: Collection.sources(),
          audit: audit(),
          clock: (-> DateTime.t()),
          capabilities: map() | (binary() -> list() | :unavailable),
          equality_accounts: MapSet.t(binary())
        }
  @type terminal :: %{
          required(:deployment) => binary(),
          required(:account_id) => binary(),
          required(:runtime_id) => binary(),
          required(:release_id) => binary(),
          required(:epoch) => binary(),
          required(:root_id) => binary(),
          required(:observation_id) => binary(),
          required(:event_id) => binary(),
          required(:seq) => pos_integer(),
          required(:mono_us) => integer(),
          required(:triggered_at) => DateTime.t(),
          required(:kind) => :handle_event,
          required(:phase) => :stop | :exception,
          required(:action) => binary() | nil,
          required(:duration_us) => non_neg_integer() | nil,
          optional(:detail) => map()
        }
  @origin ~w(deployment account_id runtime_id release_id epoch root_id observation_id action triggered_at)a
  @binding ~w(deployment account_id runtime_id rule_id observation_id trigger_event_id link)a

  @doc "Builds inert worker dependencies. Capabilities are locally resolved per tenant."
  @spec new(Policy.t(), binary(), map(), audit(), keyword()) :: t()
  def new(policy, runtime_id, sources, audit, options \\ []) when is_function(audit, 1) do
    pin = Policy.pin(policy)

    %{
      policy: policy,
      limits: Policy.limits(policy),
      pin: pin,
      runtime_id: runtime_id,
      sources:
        Map.put(sources, :pin, fn ->
          Repo.one(lock(PolicyPin.binding_for(pin.deployment), "FOR SHARE"),
            log: false,
            telemetry_event: nil
          )
        end),
      audit: audit,
      clock: Keyword.get(options, :clock, &database_time/0),
      capabilities: Keyword.get(options, :capabilities, %{}),
      equality_accounts: MapSet.new(Keyword.get(options, :equality_accounts, []))
    }
  end

  @doc "Returns the existing scoped claim before charging a new reservation."
  @spec reserve(t(), terminal()) :: result()
  def reserve(ctx, event) do
    with {:ok, rule} <- match_trigger(ctx, event) do
      transaction(ctx, &reserve_locked(ctx, &1, header(ctx, event, rule)))
    end
  end

  defp reserve_locked(ctx, total, claim) do
    grant = authorize(ctx, claim)
    now = ctx.clock.()

    case find(claim) do
      nil -> insert(ctx, total, grant, claim, now)
      row -> verify(row, claim, now)
    end
  end

  @doc "Commits immutable evidence and initial delivery state, or abandons an unsafe cut."
  @spec seal(t(), binary(), terminal(), Evidence.cut() | :cancelled, (-> boolean())) :: result()
  def seal(ctx, id, event, cut, current? \\ fn -> true end) do
    with true <- Fields.id?(id, "inc_"),
         {:ok, rule} <- match_trigger(ctx, event) do
      evidence = if cut == :cancelled, do: :invalid, else: Evidence.build(ctx, rule, event, cut)

      ctx = %{ctx | capabilities: modes(ctx.capabilities, rule.link, event.account_id)}
      transaction(ctx, &seal_locked(ctx, &1, header(ctx, event, rule), id, evidence, current?))
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp modes(_, :off, _), do: %{}

  defp modes(provider, _, account) when is_function(provider, 1),
    do: %{account => provider.(account)}

  defp modes(map, _, _), do: map

  defp seal_locked(ctx, total, claim, id, evidence, current?) do
    grant = authorize(ctx, claim)

    case find(claim) do
      %{id: ^id} = row ->
        now = ctx.clock.()
        verify(row, claim, now)
        finish(ctx, total, grant, row, if(current?.(), do: evidence, else: :invalid), now)

      _ ->
        Repo.rollback(:not_found)
    end
  end

  defp match_trigger(%{runtime_id: boot} = ctx, %{runtime_id: boot} = event),
    do: Rules.match_rule(ctx.policy, event)

  defp match_trigger(_, _), do: {:error, :invalid_trigger}

  defp header(ctx, event, rule) do
    event
    |> Map.take(@origin)
    |> Map.merge(%{
      generation: ctx.pin.generation,
      trigger_event_id: event.event_id,
      rule_id: rule.id,
      link: rule.link,
      projection:
        if(Rules.captured?(ctx.policy, event), do: "prod-operation-v1", else: "prod-v1"),
      triggered_at: usec(event.triggered_at)
    })
  end

  defp authorize(ctx, claim) do
    case Collection.capture(ctx.policy, Map.take(claim, @binding), ctx.sources) do
      {:ok, grant} -> grant
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp find(claim) do
    Repo.one(
      from(i in Incident.scoped(claim),
        where:
          i.rule_id == ^claim.rule_id and i.observation_id == ^claim.observation_id and
            i.trigger_event_id == ^claim.trigger_event_id,
        lock: "FOR UPDATE"
      ),
      log: false,
      telemetry_event: nil
    )
  end

  defp verify(row, claim, now) do
    cond do
      row.schema_version != "runtime.production.v1" or
          row.projection not in Incident.projections() ->
        Repo.rollback(:incompatible_version)

      Map.take(row, Map.keys(claim)) != claim ->
        Repo.rollback(:forbidden)

      not DateTime.before?(now, row.expires_at) ->
        Repo.rollback(:expired)

      true ->
        receipt(row)
    end
  end

  defp receipt(row), do: Map.take(row, [:id, :state])

  defp insert(ctx, total, grant, claim, now) do
    start = if DateTime.before?(now, claim.triggered_at), do: usec(now), else: claim.triggered_at
    expiry = DateTime.add(start, ctx.limits.retention_seconds)

    if DateTime.after?(claim.triggered_at, DateTime.add(now, 1)) or
         not DateTime.before?(now, expiry),
       do: Repo.rollback(:expired)

    row = struct!(Incident, claim)

    row = %{
      row
      | id: "inc_" <> Base.encode16(Ecto.UUID.bingenerate(), case: :lower),
        reserved_at: usec(now),
        reserved_bytes: ctx.limits.incident_bytes,
        expires_at: expiry,
        pending_until: DateTime.add(usec(now), 15)
    }

    Budget.reserve(total, row, ctx.limits)
    Repo.insert!(row, log: false, telemetry_event: nil)
    record(ctx, :reserved, grant, row)
    receipt(row)
  end

  defp finish(_, _, _, %{state: state} = row, _, _) when state != :pending, do: receipt(row)

  defp finish(ctx, total, grant, row, evidence, now) do
    if evidence == :invalid or not DateTime.before?(now, row.pending_until) do
      abandon(ctx, total, grant, row)
    else
      {:ok, data, bytes} = evidence

      sealed =
        transition(row,
          state: :sealed,
          sealed_at: usec(now),
          evidence: data,
          encoded_bytes: bytes
        )

      Budget.settle(total, row, bytes)
      state = link(ctx, sealed)
      record_all(ctx, [{:sealed, grant, row.id}, {{:attachment, state}, grant, row.id}])
      receipt(sealed)
    end
  end

  defp link(ctx, row) do
    modes = Map.get(ctx.capabilities, row.account_id, :unavailable)
    state = IncidentSink.project(row.link, modes, :pending)

    Repo.insert!(
      %IncidentLink{
        incident_id: row.id,
        account_id: row.account_id,
        deployment: row.deployment,
        sink: "local",
        state: state,
        due_at: if(state == :pending, do: row.sealed_at)
      },
      log: false,
      telemetry_event: nil
    )

    state
  end

  defp abandon(ctx, total, grant, row) do
    abandoned = transition(row, state: :abandoned)
    Budget.settle(total, row, 0)
    record(ctx, :abandoned, grant, row)
    receipt(abandoned)
  end

  defp transition(row, attrs) do
    row
    |> Ecto.Changeset.change([pending_until: nil, reserved_bytes: nil] ++ attrs)
    |> Repo.update!(log: false, telemetry_event: nil)
  end

  @doc """
  Reaps overdue workers and purges expired rows in one locked deployment batch.
  Retention runs even after revocation. Maintenance uses the operator policy
  snapshot for audit attribution only and never authorizes evidence access.
  """
  @spec sweep(t()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def sweep(ctx), do: maintain(ctx, :due)

  @doc "Immediate bounded purge for an account removed from the deployment policy."
  @spec purge_removed(t(), binary()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def purge_removed(ctx, account_id) do
    if Fields.uuid?(account_id) and Policy.account(ctx.policy, ctx.pin, account_id) == :error,
      do: maintain(ctx, account_id),
      else: {:error, :forbidden}
  end

  defp maintain(ctx, target) do
    transaction(ctx, fn total ->
      now = ctx.clock.()
      deployment = ctx.pin.deployment
      batch = ctx.limits.sweep_batch

      rows =
        from(i in Incident,
          where: i.deployment == ^deployment,
          order_by: [i.expires_at, i.id],
          limit: ^batch,
          lock: "FOR UPDATE SKIP LOCKED",
          select:
            struct(
              i,
              ^(@binding ++
                  [:id, :state, :expires_at, :pending_until, :reserved_bytes, :encoded_bytes])
            )
        )
        |> targets(ctx, target, now)
        |> Repo.all(log: false, telemetry_event: nil)

      Budget.release(total, rows)
      expire_windows(deployment, now, batch)

      {abandoned, purged} =
        Enum.split_with(rows, &(target == :due and DateTime.before?(now, &1.expires_at)))

      cleanup(abandoned, :abandoned)
      cleanup(purged, :purged)
      record_all(ctx, events(ctx, abandoned, :abandoned) ++ events(ctx, purged, :purged))
      length(rows)
    end)
  end

  defp targets(query, _, :due, now),
    do: where(query, [i], i.expires_at <= ^now or i.pending_until <= ^now)

  defp targets(query, ctx, id, _) do
    if ctx.sources.pin.() != ctx.pin, do: Repo.rollback(:forbidden)
    where(query, [i], i.account_id == ^id)
  end

  defp cleanup([], _), do: :ok

  defp cleanup(rows, event) do
    ids = Enum.map(rows, & &1.id)
    query = from(i in Incident, where: i.id in ^ids)
    count = length(rows)
    opts = [log: false, telemetry_event: nil]

    {^count, _} =
      case event do
        :abandoned ->
          Repo.update_all(
            query,
            [set: [state: :abandoned, pending_until: nil, reserved_bytes: nil]],
            opts
          )

        :purged ->
          Repo.delete_all(query, opts)
      end
  end

  defp events(ctx, rows, event) do
    Enum.map(rows, fn row ->
      {event, %{actor: :system, binding: Map.take(row, @binding), policy: ctx.pin}, row.id}
    end)
  end

  defp expire_windows(deployment, now, batch) do
    expired =
      from(q in Quota,
        where:
          q.deployment == ^deployment and
            q.metric in [:captures, :cooldown] and q.expires_at <= ^now,
        select: q.id,
        limit: ^batch
      )

    Repo.delete_all(from(q in Quota, where: q.id in subquery(expired)),
      log: false,
      telemetry_event: nil
    )
  end

  defp record(ctx, event, grant, row), do: record_all(ctx, [{event, grant, row.id}])

  defp record_all(_, []), do: :ok

  defp record_all(ctx, events) do
    result =
      try do
        ctx.audit.(events)
      catch
        _, _ -> {:error, :audit_unavailable}
      end

    Enum.each(events, fn {event, _, _} ->
      case Ledger.transition(event, result) do
        :ok -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp transaction(ctx, fun) do
    Repo.transact(
      fn ->
        total = Budget.lock(ctx.pin.deployment)
        {:ok, fun.(total)}
      end,
      timeout: 2000,
      log: false,
      telemetry_event: nil
    )
  rescue
    _ -> {:error, :store_unavailable}
  catch
    :exit, _ -> {:error, :store_unavailable}
  end

  defp database_time do
    [[now]] =
      Repo.query!("SELECT statement_timestamp() AT TIME ZONE 'UTC'", [],
        log: false,
        telemetry_event: nil
      ).rows

    DateTime.from_naive!(now, "Etc/UTC")
  end

  defp usec(%{microsecond: {us, _}} = at), do: %{at | microsecond: {us, 6}}
end
