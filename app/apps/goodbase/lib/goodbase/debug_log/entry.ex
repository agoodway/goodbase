defmodule GoodBase.DebugLog.Entry do
  @moduledoc """
  One stored debug log entry: a telemetry event as a handler projected it.

  Entries are written once by `GoodBase.DebugLog.Writer` and never changed,
  so there is no changeset and no `updated_at`. `account_id` is a plain id
  with no association, because an entry can outlive its account.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: false}
  schema "debug_log_entries" do
    field :event, :string
    field :level, :string, default: "info"
    field :account_id, :binary_id
    field :correlation_id, :string
    field :occurred_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
    field :data, :map, redact: true
  end
end
