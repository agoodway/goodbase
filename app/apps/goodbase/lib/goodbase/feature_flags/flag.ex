defmodule GoodBase.FeatureFlags.Flag do
  @moduledoc """
  A named switch, on or off for the whole installation.

  The name is what code checks with `GoodBase.FeatureFlags.enabled?/1`: lowercase
  letters, digits and underscores, starting with a letter, such as
  `new_checkout`. It is set when the flag is created and never changes, so a
  check in code cannot silently stop matching.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "feature_flags" do
    field :name, :string
    field :description, :string
    field :enabled, :boolean, default: false
    field :account_count, :integer, virtual: true, default: 0

    timestamps(type: :utc_datetime)
  end

  @doc "Casts a new flag's name, description and initial state."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(flag, attrs) do
    flag
    |> cast(attrs, [:name, :description, :enabled])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name])
    |> validate_length(:name, max: 60)
    |> validate_format(:name, ~r/\A[a-z][a-z0-9_]*\z/,
      message: "use a-z, 0-9 and _, starting with a letter"
    )
    |> validate_length(:description, max: 500)
    |> unique_constraint(:name)
  end
end
