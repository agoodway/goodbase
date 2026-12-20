defmodule GoodBase.FeatureFlags.FlagUser do
  @moduledoc """
  Per-user override (`enabled: true` to force on, `enabled: false` to force off)
  for a feature flag.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.User
  alias GoodBase.FeatureFlags.Flag

  @type t :: %__MODULE__{}

  @primary_key false

  schema "feature_flag_users" do
    belongs_to :feature_flag, Flag, type: :binary_id, primary_key: true
    belongs_to :user, User, type: :binary_id, primary_key: true
    field :enabled, :boolean, default: true

    timestamps(type: :utc_datetime)
  end

  @doc "Builds a changeset for setting a per-user override on `flag`."
  @spec changeset(Flag.t(), User.t(), boolean()) :: Ecto.Changeset.t()
  def changeset(%Flag{id: flag_id}, %User{id: user_id}, enabled \\ true) do
    %__MODULE__{}
    |> cast(%{feature_flag_id: flag_id, user_id: user_id, enabled: enabled}, [
      :feature_flag_id,
      :user_id,
      :enabled
    ])
    |> validate_required([:feature_flag_id, :user_id, :enabled])
    |> foreign_key_constraint(:feature_flag_id, name: :feature_flag_users_feature_flag_id_fkey)
    |> foreign_key_constraint(:user_id, name: :feature_flag_users_user_id_fkey)
  end
end
