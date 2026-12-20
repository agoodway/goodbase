defmodule GoodBase.FeatureFlags.FlagGroup do
  @moduledoc """
  Per-group override (`enabled: true` to force on, `enabled: false` to force
  off) for a feature flag.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.FeatureFlags.{Flag, GroupCatalog}

  @type t :: %__MODULE__{}

  @primary_key false

  schema "feature_flag_groups" do
    belongs_to :feature_flag, Flag, type: :binary_id, primary_key: true
    field :group_key, :string, primary_key: true
    field :enabled, :boolean, default: true

    timestamps(type: :utc_datetime)
  end

  @doc "Builds a changeset for setting a group override on `flag`."
  @spec changeset(Flag.t(), String.t(), boolean()) :: Ecto.Changeset.t()
  def changeset(%Flag{id: flag_id}, group_key, enabled \\ true) do
    %__MODULE__{}
    |> cast(%{feature_flag_id: flag_id, group_key: group_key, enabled: enabled}, [
      :feature_flag_id,
      :group_key,
      :enabled
    ])
    |> validate_required([:feature_flag_id, :group_key, :enabled])
    |> validate_group_key()
    |> foreign_key_constraint(:feature_flag_id, name: :feature_flag_groups_feature_flag_id_fkey)
  end

  defp validate_group_key(changeset) do
    validate_change(changeset, :group_key, fn :group_key, key ->
      case GroupCatalog.fetch(key) do
        {:ok, _group} -> []
        :error -> [group_key: "is not a registered feature flag group"]
      end
    end)
  end
end
