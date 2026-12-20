defmodule GoodBase.DataMigration.Run do
  @moduledoc "One execution of a definition. Use cursor/1 to unwrap arbitrary JSON cursor values."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "data_migration_runs" do
    field :definition_id, :integer
    field :deployment_id, :integer
    field :execution_key, :string
    field :desired_digest, :string
    field :desired_revision, :integer

    field :status, Ecto.Enum,
      values: [:pending, :running, :retry, :paused, :failed, :completed, :needs_review, :retired]

    field :revision, :integer, default: 1
    field :attempts, :integer, default: 0
    field :next_retry_at, :utc_datetime_usec
    field :cursor, :map, redact: true
    field :progress, :integer, default: 0
    field :total, :integer
    field :token, :integer, default: 0
    field :lease_expires_at, :utc_datetime_usec
    field :error_code, :string
    field :inserted_at, :utc_datetime_usec, read_after_writes: true
    field :updated_at, :utc_datetime_usec, read_after_writes: true
  end

  @doc "Return the last committed JSON value, or nil for the first batch."
  @spec cursor(t()) :: term()
  def cursor(%__MODULE__{cursor: nil}), do: nil
  def cursor(%__MODULE__{cursor: %{"value" => v}}), do: v
end
