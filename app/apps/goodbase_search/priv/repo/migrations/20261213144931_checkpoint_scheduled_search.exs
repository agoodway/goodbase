defmodule GoodBase.Repo.Migrations.CheckpointScheduledSearch do
  use Ecto.Migration

  def change do
    create table(:search_sweeps, primary_key: false) do
      add :resource, :text, primary_key: true
      add :phase, :text, null: false
      add :cursor, :text
      add :stop_at, :text
      add :requested, :bigint, null: false
      add :finished_at, :utc_datetime_usec
    end
  end
end
