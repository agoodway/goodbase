defmodule GoodBase.Observability.Migrations.LiveBytes do
  use Ecto.Migration

  @support [collectors: 2048, receipts: 512, invalidations: 512]

  def change do
    execute(
      "SELECT pg_advisory_xact_lock(hashtextextended('goodbase_observability', 0))",
      "SELECT 1"
    )

    alter table(:capacity) do
      add(:live_bytes, :bigint, null: false, default: 0)
    end

    create(constraint(:capacity, :capacity_live_bytes, check: "live_bytes >= 0"))

    # Older writers and retention workers only adjust minute_rows. Keep them
    # accounting for bytes too, without scanning a transition table of histograms.
    execute(
      """
      CREATE FUNCTION goodbase_observability.account_minute_bytes() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        NEW.live_bytes := NEW.live_bytes + (NEW.minute_rows - OLD.minute_rows) * 2048;
        RETURN NEW;
      END
      $$
      """,
      "DROP FUNCTION goodbase_observability.account_minute_bytes()"
    )

    execute(
      """
      CREATE TRIGGER account_live_bytes BEFORE UPDATE OF minute_rows ON goodbase_observability.capacity
      FOR EACH ROW EXECUTE FUNCTION goodbase_observability.account_minute_bytes()
      """,
      "DROP TRIGGER account_live_bytes ON goodbase_observability.capacity"
    )

    # Upserts and duplicate gaps only consume space on actual insertion. Transition
    # tables let us charge once per statement, not once per inserted range.
    execute(
      """
      CREATE FUNCTION goodbase_observability.account_live_bytes() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE added bigint;
      BEGIN
        SELECT count(*) * TG_ARGV[0]::bigint INTO added FROM changed;
        IF added <> 0 THEN
          UPDATE goodbase_observability.capacity SET live_bytes = live_bytes + added WHERE singleton;
          IF NOT FOUND THEN RAISE EXCEPTION 'missing capacity'; END IF;
        END IF;
        RETURN NULL;
      END
      $$
      """,
      "DROP FUNCTION goodbase_observability.account_live_bytes()"
    )

    for {table, bytes} <- @support do
      execute(
        """
        CREATE TRIGGER account_live_bytes AFTER INSERT ON goodbase_observability.#{table}
        REFERENCING NEW TABLE AS changed FOR EACH STATEMENT
        EXECUTE FUNCTION goodbase_observability.account_live_bytes('#{bytes}')
        """,
        "DROP TRIGGER account_live_bytes ON goodbase_observability.#{table}"
      )

      execute(
        """
        CREATE TRIGGER release_live_bytes AFTER DELETE ON goodbase_observability.#{table}
        REFERENCING OLD TABLE AS changed FOR EACH STATEMENT
        EXECUTE FUNCTION goodbase_observability.account_live_bytes('-#{bytes}')
        """,
        "DROP TRIGGER release_live_bytes ON goodbase_observability.#{table}"
      )
    end

    execute(
      """
      UPDATE goodbase_observability.capacity SET
        minute_rows = (SELECT count(*) FROM goodbase_observability.minutes),
        live_bytes = minute_rows * 2048
                   + (SELECT count(*) * 2048 FROM goodbase_observability.collectors)
                   + (SELECT count(*) * 512 FROM goodbase_observability.receipts)
                   + (SELECT count(*) * 512 FROM goodbase_observability.invalidations)
      """,
      "SELECT 1"
    )
  end
end
