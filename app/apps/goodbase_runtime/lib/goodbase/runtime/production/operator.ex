defmodule GoodBase.Runtime.Production.Operator do
  @moduledoc """
  Deployment policy changes for a trusted, local release eval only.

  Run with a dedicated operator login in a separate VM using
  `Ecto.Migrator.with_repo/2` to start GoodBase.Repo. Only that login should
  have INSERT and policy mutation privileges on runtime_policy_pins.
  Never give the running application the operator credentials.
  """

  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.{Audit, Fields, Incidents, Policy}
  alias GoodBase.Runtime.Production.Storage.PolicyPin

  @opts [log: false, telemetry_event: nil, timeout: 2_000]
  @generations 1..9_223_372_036_854_775_807

  @type result ::
          {:ok, :applied | :unchanged}
          | {:error,
             :invalid_policy
             | :invalid_generation
             | :conflict
             | :forbidden
             | :audit_unavailable
             | :store_unavailable}

  @doc """
  Provision with `:absent`, or rotate from the expected generation to a higher one.
  Only an exact match of the enabled target pin counts as an unchanged retry.
  """
  @spec provision(keyword(), :absent | pos_integer()) :: result()
  def provision(options, expected) do
    case Policy.parse(options) do
      {:ok, policy} ->
        provision_pin(Policy.pin(policy), expected, Policy.limits(policy).retention_seconds)

      _ ->
        {:error, :invalid_policy}
    end
  end

  @doc """
  Run a bounded retention batch without activating collection or reads. Pass
  the last deployed policy when disabled. For immediate account removal pass
  its ID and the current policy that excludes it, verified under the pin lock.
  """
  @spec sweep(keyword(), :due | binary()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def sweep(options, target \\ :due) do
    case Policy.parse(options) do
      {:ok, policy} ->
        ctx = Incidents.new(policy, "maintenance", %{}, &Audit.transitions/1)
        if target == :due, do: Incidents.sweep(ctx), else: Incidents.purge_removed(ctx, target)

      _ ->
        {:error, :invalid_policy}
    end
  end

  defp provision_pin(pin, :absent, retention) do
    transact(fn ->
      opts = [on_conflict: :nothing, conflict_target: [:deployment]] ++ @opts

      case Repo.insert_all(PolicyPin, [Map.put(pin, :retention_seconds, retention)], opts) do
        {1, _} -> audit(pin)
        {0, _} -> retry(locked(pin.deployment), pin)
      end
    end)
  end

  defp provision_pin(pin, expected, retention)
       when expected in @generations and expected < pin.generation do
    transact(fn ->
      case locked(pin.deployment) do
        %{generation: ^expected} -> replace(pin, retention)
        current -> retry(current, pin)
      end
    end)
  end

  defp provision_pin(_, _, _), do: {:error, :invalid_generation}

  @doc "Disable only the named generation. A disabled pin stays in place until rotation."
  @spec disable(binary(), pos_integer()) :: result()
  def disable(deployment, generation) do
    if Fields.label?(deployment) and generation in @generations do
      transact(fn -> disable_pin(locked(deployment), generation) end)
    else
      {:error, :invalid_generation}
    end
  end

  defp disable_pin(%{generation: generation, enabled: false}, generation), do: {:ok, :unchanged}

  defp disable_pin(%{generation: generation} = pin, generation),
    do: replace(%{pin | enabled: false}, nil)

  defp disable_pin(_, _), do: {:error, :conflict}

  defp locked(deployment) do
    Repo.one(lock(PolicyPin.binding_for(deployment), "FOR UPDATE"), @opts)
  end

  defp retry(pin, pin), do: {:ok, :unchanged}
  defp retry(_, _), do: {:error, :conflict}

  defp replace(pin, retention) do
    query =
      from(p in PolicyPin, where: p.deployment == ^pin.deployment) |> retention_change(retention)

    fields = [generation: pin.generation, digest: pin.digest, enabled: pin.enabled]
    {1, _} = Repo.update_all(query, [set: fields], @opts)
    audit(pin)
  end

  defp retention_change(query, nil), do: query

  defp retention_change(query, seconds) do
    from(p in query,
      update: [
        set: [
          retention_seconds: ^seconds,
          retention_uncertain_before:
            fragment(
              "CASE WHEN ? IS NULL OR ? < ? THEN statement_timestamp() AT TIME ZONE 'UTC' ELSE ? END",
              p.retention_seconds,
              p.retention_seconds,
              ^seconds,
              p.retention_uncertain_before
            )
        ]
      ]
    )
  end

  defp audit(pin) do
    change = Map.take(pin, [:deployment, :generation, :enabled])
    with :ok <- Audit.policy(change), do: {:ok, :applied}
  end

  defp transact(change) do
    if Repo.in_transaction?() do
      {:error, :store_unavailable}
    else
      Repo.transact(fn -> authorized_change(change) end, @opts)
    end
  catch
    _, _ -> {:error, :store_unavailable}
  end

  # Application readers need row locks. Require full provisioning rights
  # even for a disable or a retry that would otherwise perform no write.
  defp authorized_change(change) do
    result =
      Repo.query!(
        """
        SELECT has_table_privilege('runtime_policy_pins', 'INSERT')
           AND has_column_privilege('runtime_policy_pins', 'generation', 'UPDATE')
           AND has_column_privilege('runtime_policy_pins', 'digest', 'UPDATE')
           AND has_column_privilege('runtime_policy_pins', 'enabled', 'UPDATE')
           AND has_column_privilege('runtime_policy_pins', 'retention_seconds', 'UPDATE')
           AND has_column_privilege('runtime_policy_pins', 'retention_uncertain_before', 'UPDATE')
        """,
        [],
        @opts
      )

    case result.rows do
      [[true]] -> change.()
      _ -> {:error, :forbidden}
    end
  end
end
