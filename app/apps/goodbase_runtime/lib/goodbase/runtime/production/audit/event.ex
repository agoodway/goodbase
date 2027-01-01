defmodule GoodBase.Runtime.Production.Audit.Event do
  @moduledoc "Closed field projection for the production ledger."

  alias GoodBase.Runtime.Production.{Fields, Ledger}

  @gaps ~w(source_absent startup eviction sampling attribution_loss collector_overflow
           node_loss clock_uncertainty truncation event_limit byte_limit node_unavailable
           store_unavailable deadline disabled dropped expired incomplete)a

  @doc "Mint a new server identifier."
  def request_id, do: "req_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  @doc "Project the verified grant or minimal anonymous outcome."
  def read(request, outcome, grant, summary) do
    %{id: id, operation: operation, started: started} = request
    row = disposition(id, operation, outcome)

    case grant do
      nil ->
        false = outcome in [:complete, :partial]
        row

      %{actor: actor, binding: %{operation: ^operation} = reader}
      when actor in [:human, :agent] ->
        row
        |> Map.merge(scope(grant))
        |> Map.merge(%{
          grant_id: reader.grant_id,
          user_id: reader.user_id,
          purpose: reader.reason,
          elapsed_us: System.monotonic_time(:microsecond) - started
        })
        |> Map.merge(summary)
    end
  end

  defp disposition(id, op, status) when status in [:complete, :partial] do
    %{disposition(id, op, :attempt) | disposition: status}
  end

  defp disposition(id, op, outcome) do
    {:ok, row} = Ledger.pre_auth(id, op, nil, outcome)
    row
  end

  @doc "Validate the closed summary of an authorized response."
  def summary(operation, %{bytes: bytes, gap_codes: gaps} = fields)
      when bytes in 0..65_536 and is_list(gaps) and length(gaps) <= 32 do
    true = Enum.all?(gaps, &(&1 in @gaps))
    ids = resource(operation, Map.drop(fields, [:bytes, :gap_codes]))

    Map.merge(ids, %{
      bytes: bytes,
      gap_codes: if(gaps != [], do: Enum.map(gaps, &Atom.to_string/1))
    })
  end

  defp resource(:incident, %{incident_id: id} = ids) when map_size(ids) == 1 do
    true = Fields.id?(id, "inc_")
    ids
  end

  defp resource(:observation, %{observation_id: id} = ids) when map_size(ids) == 1 do
    true = observation?(id)
    ids
  end

  defp resource(op, ids)
       when op in [:nodes, :observations, :incidents, :operation_examples] and map_size(ids) == 0,
       do: ids

  @doc "Persist only the deployment and generation of a changed policy."
  def policy(%{deployment: deployment, generation: generation, enabled: enabled})
      when is_boolean(enabled) and generation in 1..9_223_372_036_854_775_807 do
    true = Fields.label?(deployment)

    %{
      actor: :system,
      deployment: deployment,
      generation: generation,
      request_id: request_id(),
      disposition: :complete,
      operation: if(enabled, do: :policy_activated, else: :policy_disabled)
    }
  end

  @doc "Record which superadmin approved or revoked a login for one account."
  def login(event, %{deployment: deployment, generation: generation}, approval, user_id)
      when event in [:login_approved, :login_revoked] do
    %{
      actor: :human,
      deployment: deployment,
      generation: generation,
      account_id: approval.account_id,
      grant_id: approval.grant_id,
      user_id: user_id,
      request_id: request_id(),
      operation: event,
      disposition: :complete
    }
  end

  @doc "Project an aggregate of admission drops."
  def drops(%{actor: :system, binding: trigger} = grant, reason, count)
      when reason in [
             :cooldown,
             :capacity,
             :rate_limited,
             :collector_overflow,
             :overload,
             :quota,
             :expired
           ] and
             count in 1..9_223_372_036_854_775_807 do
    true = Fields.label?(trigger.rule_id)

    Map.merge(scope(grant), %{
      request_id: request_id(),
      operation: :drops,
      disposition: :complete,
      rule_id: trigger.rule_id,
      gap_codes: [Atom.to_string(reason)],
      count: count
    })
  end

  @doc "Project a single incident state change."
  def transition(event, %{actor: :system, binding: trigger} = grant, incident_id) do
    :ok = Ledger.transition(event, :ok)
    true = Fields.id?(incident_id, "inc_") and observation?(trigger.observation_id)
    true = Fields.label?(trigger.rule_id) and Fields.id?(trigger.runtime_id, "ri_")

    {operation, disposition} =
      case event do
        {:attachment, state} -> {:attachment, state}
        op when op in [:reserved, :sealed, :abandoned, :purged] -> {op, :complete}
      end

    Map.merge(scope(grant), %{
      request_id: request_id(),
      operation: operation,
      disposition: disposition,
      rule_id: trigger.rule_id,
      incident_id: incident_id,
      observation_id: trigger.observation_id
    })
  end

  defp scope(%{
         actor: actor,
         binding: %{deployment: deployment, account_id: account, runtime_id: boot},
         policy: %{deployment: deployment, generation: generation}
       }) do
    %{
      actor: actor,
      generation: generation,
      deployment: deployment,
      account_id: account,
      runtime_id: boot
    }
  end

  defp observation?(<<"obs_", epoch::binary-size(32), "_", trial::binary-size(32)>>),
    do: Fields.id?(epoch, "") and Fields.id?(trial, "")

  defp observation?(_), do: false
end
