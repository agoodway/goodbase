defmodule GoodBase.Observability.Migrations.CreateObservability do
  use Ecto.Migration

  def change do
    create table(:storage_info, primary_key: false) do
      add(:singleton, :boolean, primary_key: true, default: true)
      add(:target_id, :uuid, null: false)
      add(:epoch, :uuid, null: false)
      add(:version, :integer, null: false, default: 1)
      add(:fenced, :boolean, null: false, default: false)
    end

    create(constraint(:storage_info, :storage_info_singleton, check: "singleton"))

    execute(
      """
      INSERT INTO goodbase_observability.storage_info (target_id, epoch)
      SELECT split_part(marker, ':', 2)::uuid, split_part(marker, ':', 3)::uuid
      FROM (SELECT obj_description('goodbase_observability'::regnamespace, 'pg_namespace') AS marker) pin
      """,
      "DELETE FROM goodbase_observability.storage_info"
    )

    create table(:collectors, primary_key: false) do
      add(:epoch, :uuid, primary_key: true)
      add(:collector_id, :uuid, primary_key: true)
      add(:node_id, :text, null: false)
      add(:boot_id, :uuid, null: false)
      add(:build_id, :text, null: false)
      add(:rollout_id, :text, null: false)
      timestamps(type: :timestamptz, default: fragment("now()"))
    end

    create(
      constraint(:collectors, :collector_identifiers,
        check: """
        octet_length(node_id) BETWEEN 1 AND 255 AND
        octet_length(build_id) BETWEEN 1 AND 128 AND
        octet_length(rollout_id) BETWEEN 1 AND 128
        """
      )
    )

    schema = String.replace(prefix(), "\"", "\"\"")
    validator = ~s("#{schema}".valid_bins)

    execute(
      """
      CREATE FUNCTION #{validator}(bigint[], bigint) RETURNS boolean
      LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
        SELECT array_ndims($1) = 1 AND array_lower($1, 1) = 1 AND count(bin) = 61 AND count(*) = 61
               AND min(bin) >= 0 AND sum(bin) = $2
        FROM unnest($1) AS bins(bin)
      $$
      """,
      "DROP FUNCTION #{validator}(bigint[], bigint)"
    )

    create table(:minutes, primary_key: false) do
      add(:epoch, :uuid, primary_key: true)
      add(:minute, :timestamptz, primary_key: true)
      add(:collector_id, :uuid, primary_key: true)
      add(:metric, :text, primary_key: true)
      add(:subject, :text, primary_key: true)
      add(:outcome, :text, primary_key: true)
      add(:revision, :integer, primary_key: true)
      add(:layout, :integer, primary_key: true, default: 1)
      add(:count, :bigint, null: false, default: 0)
      add(:timed_count, :bigint, null: false, default: 0)
      add(:sum_us, :bigint, null: false, default: 0)

      add(:bins, {:array, :bigint},
        null: false,
        default: fragment("array_fill(0::bigint, ARRAY[61])")
      )

      add(:partial, :boolean, null: false, default: false)
      add(:dropped, :bigint, null: false, default: 0)
      add(:lost_minutes, :bigint, null: false, default: 0)
    end

    create(index(:minutes, [:metric, :subject, :minute, :collector_id]))

    create(
      constraint(:minutes, :minute_dimensions,
        check: """
        isfinite(minute) AND minute = date_trunc('minute', minute, 'UTC') AND
        octet_length(metric) BETWEEN 1 AND 32 AND
        octet_length(subject) BETWEEN 1 AND 80 AND
        octet_length(outcome) BETWEEN 1 AND 24 AND revision > 0
        """
      )
    )

    create(
      constraint(:minutes, :minute_counters,
        check: """
        count >= 0 AND timed_count BETWEEN 0 AND count AND sum_us >= 0 AND
        dropped >= 0 AND lost_minutes >= 0
        """
      )
    )

    create(
      constraint(:minutes, :minute_histogram,
        check: "layout = 1 AND #{validator}(bins, timed_count)"
      )
    )

    create table(:receipts, primary_key: false) do
      add(:epoch, :uuid, primary_key: true)
      add(:batch_id, :uuid, primary_key: true)
      add(:digest, :binary, null: false)
      add(:inserted_at, :timestamptz, null: false, default: fragment("now()"))
    end

    create table(:invalidations, primary_key: false) do
      add(:epoch, :uuid, primary_key: true)
      add(:collector_id, :uuid, primary_key: true)
      add(:start_minute, :timestamptz, primary_key: true)
      add(:end_minute, :timestamptz, primary_key: true)
    end

    create(
      constraint(:invalidations, :invalidation_interval,
        check: """
        isfinite(start_minute) AND isfinite(end_minute) AND start_minute < end_minute AND
        start_minute = date_trunc('minute', start_minute, 'UTC') AND
        end_minute = date_trunc('minute', end_minute, 'UTC')
        """
      )
    )
  end
end
