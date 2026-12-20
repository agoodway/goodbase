defmodule GoodBase.Issues.Error do
  @moduledoc """
  Grouped local error record stored in `issues_errors`.

  Errors are deduplicated by 64-character SHA-256 `fingerprint` and accumulate
  individual `GoodBase.Issues.Occurrence` rows.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Issues.Occurrence

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @sources ~w(server browser)
  @statuses ~w(unresolved resolved)

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          fingerprint: String.t() | nil,
          source: String.t(),
          kind: String.t() | nil,
          reason: String.t() | nil,
          source_line: String.t(),
          source_function: String.t(),
          status: String.t(),
          muted: boolean(),
          occurrence_count: pos_integer(),
          first_occurrence_at: DateTime.t() | nil,
          last_occurrence_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "issues_errors" do
    field :fingerprint, :string
    field :source, :string, default: "server"
    field :kind, :string
    field :reason, :string
    field :source_line, :string, default: "-"
    field :source_function, :string, default: "-"
    field :status, :string, default: "unresolved"
    field :muted, :boolean, default: false
    field :occurrence_count, :integer, default: 1
    field :first_occurrence_at, :utc_datetime_usec
    field :last_occurrence_at, :utc_datetime_usec

    has_many :occurrences, Occurrence

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Valid error source strings."
  @spec sources() :: [String.t()]
  def sources, do: @sources

  @doc "Valid error status strings."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "Changeset for inserting a new grouped error."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(error, attrs) do
    error
    |> cast(attrs, [
      :fingerprint,
      :source,
      :kind,
      :reason,
      :source_line,
      :source_function,
      :status,
      :muted,
      :occurrence_count,
      :first_occurrence_at,
      :last_occurrence_at
    ])
    |> validate_required([
      :fingerprint,
      :source,
      :kind,
      :reason,
      :first_occurrence_at,
      :last_occurrence_at
    ])
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:status, @statuses)
    |> validate_length(:fingerprint, is: 64)
    |> validate_length(:kind, max: 255)
    |> validate_length(:source_line, max: 255)
    |> validate_length(:source_function, max: 255)
    |> unique_constraint(:fingerprint)
  end

  @doc "Changeset for updating an error's resolution or mute state."
  @spec update_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_changeset(error, attrs) do
    error
    |> cast(attrs, [:status, :muted])
    |> validate_inclusion(:status, @statuses)
  end
end
