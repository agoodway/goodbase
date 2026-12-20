defmodule GoodBase.DataMigration.Event do
  @moduledoc "Append-only transition history, excluding cursor, worker and provider payloads."
  use Ecto.Schema

  schema "data_migration_events" do
    field :run_id, :binary_id
    field :deployment_id, :integer
    field :revision, :integer
    field :action, :string
    field :actor_id, :binary_id
    field :status, :string
    field :error_code, :string
    field :inserted_at, :utc_datetime_usec, read_after_writes: true
  end
end
