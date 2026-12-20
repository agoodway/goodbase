defmodule GoodBase.Repo.Migrations.TrackSpendingWindowGenerations do
  use Ecto.Migration

  def up do
    alter table(:spending_controls) do
      add :window_generation, :bigint, null: false, default: 0
    end

    # Corrections and settlements must follow the same allocations as the backfill.
    execute "LOCK TABLE spending_calls IN SHARE ROW EXCLUSIVE MODE"

    execute """
    UPDATE spending_calls c
    SET allocations = array_append(c.allocations, to_char(c.period, 'YYYY-MM-DD') || '/service/' || e.service_account_id)
    FROM spending_executions e
    WHERE c.execution_id = e.id AND e.service_account_id IS NOT NULL
      AND c.period >= (now() AT TIME ZONE 'UTC')::date
      AND NOT ((to_char(c.period, 'YYYY-MM-DD') || '/service/' || e.service_account_id) = ANY(c.allocations))
    """

    execute """
    INSERT INTO spending_buckets (key, exposure)
    SELECT bucket, jsonb_object_agg(unit, total)
    FROM (
      SELECT bucket, u.key AS unit, sum(u.value::numeric) AS total
      FROM spending_calls c, unnest(c.allocations) AS bucket, jsonb_each_text(c.units) u
      WHERE c.period >= (now() AT TIME ZONE 'UTC')::date AND bucket LIKE '%/service/%'
      GROUP BY bucket, u.key
    ) totals GROUP BY bucket
    ON CONFLICT (key) DO UPDATE SET exposure = EXCLUDED.exposure
    """
  end

  def down do
    alter table(:spending_controls) do
      remove :window_generation
    end
  end
end
