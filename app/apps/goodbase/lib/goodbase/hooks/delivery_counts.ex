defmodule GoodBase.Hooks.DeliveryCounts do
  @moduledoc """
  Best-effort durable attempt counts, never receipts. One row per binding or rule.
  A newer revision replaces its counters, even if an older attempt finishes late.
  """
  alias GoodBase.Repo

  @doc "Records a closed decision after dispatch without changing the worker result."
  def record(target, outcome) do
    persist(target, outcome)
  catch
    _, _ -> :unavailable
  end

  defp persist(%{binding: %{account_id: a, plugin_id: p, generation: g}}, outcome) do
    increment(:binding_id, [Ecto.UUID.dump!(a), p, Ecto.UUID.dump!(g)], outcome)
  end

  defp persist(%{rule: %{account_id: a, id: id, revision: rev, bindings: [_ | _]}}, outcome) do
    increment(:rule_id, [Ecto.UUID.dump!(a), Ecto.UUID.dump!(id), rev], outcome)
  end

  defp persist(_, _), do: :ok

  for {column, source} <- [
        binding_id:
          "plugin_bindings WHERE account_id=$1 AND plugin_id=$2 AND generation=$3 AND enabled",
        rule_id: "hook_rules WHERE account_id=$1 AND id=$2 AND revision=$3 AND enabled"
      ] do
    sql = """
    INSERT INTO hook_delivery_counts AS c
      (#{column},revision,applied,duplicates,skipped,rejected,retries,failure,failed_at)
    SELECT id,revision,($4='ok')::int,($4='duplicate')::int,($4='stale')::int,
      ($4 IN ('invalid','forbidden','retired'))::int,($4='retry')::int,$5::text,
      CASE WHEN $5 IS NOT NULL THEN timezone('UTC',clock_timestamp()) END
    FROM #{source}
    ON CONFLICT (#{column}) DO UPDATE SET
      revision=excluded.revision,
      applied=excluded.applied + CASE WHEN c.revision=excluded.revision THEN c.applied ELSE 0 END,
      duplicates=excluded.duplicates + CASE WHEN c.revision=excluded.revision THEN c.duplicates ELSE 0 END,
      skipped=excluded.skipped + CASE WHEN c.revision=excluded.revision THEN c.skipped ELSE 0 END,
      rejected=excluded.rejected + CASE WHEN c.revision=excluded.revision THEN c.rejected ELSE 0 END,
      retries=excluded.retries + CASE WHEN c.revision=excluded.revision THEN c.retries ELSE 0 END,
      failure=CASE WHEN c.revision < excluded.revision OR c.failed_at IS NULL OR excluded.failed_at > c.failed_at
        THEN excluded.failure ELSE c.failure END,
      failed_at=CASE WHEN c.revision < excluded.revision THEN excluded.failed_at
        ELSE greatest(c.failed_at,excluded.failed_at) END
    WHERE c.revision <= excluded.revision
    """

    defp increment(unquote(column), params, outcome) do
      failure =
        if outcome in [:retry, :invalid, :forbidden, :retired], do: Atom.to_string(outcome)

      Repo.query(unquote(sql), params ++ [Atom.to_string(outcome), failure],
        mode: if(Repo.in_transaction?(), do: :savepoint, else: :transaction),
        timeout: 1000,
        log: false
      )
    end
  end
end
