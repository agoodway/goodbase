defmodule GoodBase.Issues.Occurrence do
  @moduledoc """
  One captured occurrence of a `GoodBase.Issues.Error`, storing its scrubbed
  context, stacktrace, breadcrumbs, and correlation metadata.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Issues.Error

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          error_id: Ecto.UUID.t() | nil,
          reason: String.t() | nil,
          stacktrace: map(),
          context: map(),
          breadcrumbs: [String.t()],
          correlation_id: String.t() | nil,
          trace_id: String.t() | nil,
          account_id: Ecto.UUID.t() | nil,
          user_id: Ecto.UUID.t() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "issues_occurrences" do
    field :reason, :string
    field :stacktrace, :map, default: %{}
    field :context, :map, default: %{}
    field :breadcrumbs, {:array, :string}, default: []
    field :correlation_id, :string
    field :trace_id, :string
    field :account_id, :binary_id
    field :user_id, :binary_id

    belongs_to :error, Error

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Changeset for inserting an immutable occurrence."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(occurrence, attrs) do
    occurrence
    |> cast(attrs, [
      :reason,
      :stacktrace,
      :context,
      :breadcrumbs,
      :correlation_id,
      :trace_id,
      :account_id,
      :user_id,
      :inserted_at
    ])
    |> validate_required([:error_id, :reason])
    |> foreign_key_constraint(:error_id)
  end
end
