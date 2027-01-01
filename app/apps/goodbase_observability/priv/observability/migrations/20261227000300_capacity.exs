defmodule GoodBase.Observability.Migrations.Capacity do
  use Ecto.Migration

  def change do
    create table(:capacity, primary_key: false) do
      add(:singleton, :boolean, primary_key: true, default: true)
      add(:minute_rows, :bigint, null: false)
      add(:last_cleanup_at, :timestamptz)
    end

    create(constraint(:capacity, :capacity_singleton, check: "singleton AND minute_rows >= 0"))

    create(index(:minutes, [:minute]))
    create(index(:minutes, [:epoch, :collector_id]))
    create(index(:invalidations, [:end_minute]))
    create(index(:receipts, [:inserted_at]))
    create(index(:collectors, [:updated_at]))

    execute(
      """
      INSERT INTO goodbase_observability.capacity (minute_rows)
      SELECT count(*) FROM goodbase_observability.minutes
      """,
      "DELETE FROM goodbase_observability.capacity"
    )
  end
end
