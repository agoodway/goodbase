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

  alias GoodBase.StorableText

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "feature_flags" do
    field :name, :string
    field :description, :string
    field :enabled, :boolean, default: false
    field :rollout_type, Ecto.Enum, values: [:none, :accounts, :users, :time], default: :none
    field :rollout_basis_points, :integer
    field :account_count, :integer, virtual: true, default: 0
    field :account_allow_count, :integer, virtual: true, default: 0
    field :account_deny_count, :integer, virtual: true, default: 0
    field :user_count, :integer, virtual: true, default: 0
    field :group_count, :integer, virtual: true, default: 0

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
    |> StorableText.validate(:description, 500)
    |> unique_constraint(:name)
  end

  @doc "Casts an existing flag's editable metadata (`description`). The name is immutable."
  @spec update_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_changeset(flag, attrs) do
    flag
    |> cast(attrs, [:description])
    |> StorableText.validate(:description, 500)
  end

  @doc "Casts and validates a flag's percentage rollout (`rollout_type` and `rollout_basis_points`)."
  @spec rollout_changeset(t(), map()) :: Ecto.Changeset.t()
  def rollout_changeset(flag, attrs) do
    flag
    |> cast(attrs, [:rollout_type, :rollout_basis_points])
    |> validate_required([:rollout_type])
    |> normalize_and_validate_rollout()
    |> check_constraint(:rollout_type, name: :feature_flags_rollout_type_valid)
    |> check_constraint(:rollout_basis_points, name: :feature_flags_rollout_consistent)
  end

  defp normalize_and_validate_rollout(changeset) do
    case get_field(changeset, :rollout_type) do
      :none ->
        put_change(changeset, :rollout_basis_points, nil)

      type when type in [:accounts, :users, :time] ->
        changeset
        |> validate_required([:rollout_basis_points])
        |> validate_number(:rollout_basis_points,
          greater_than: 0,
          less_than: 10_000,
          message: "must be between 0.01% and 99.99%"
        )

      _other ->
        changeset
    end
  end
end
