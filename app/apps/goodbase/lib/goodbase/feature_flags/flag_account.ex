defmodule GoodBase.FeatureFlags.FlagAccount do
  @moduledoc """
  A per-account override for a feature flag (`enabled: true` forces on;
  `enabled: false` forces off, overriding the flag's global state).
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.Account
  alias GoodBase.FeatureFlags.Flag

  @type t :: %__MODULE__{}

  @primary_key false
  @foreign_key_type :binary_id

  schema "feature_flag_accounts" do
    belongs_to :feature_flag, Flag, primary_key: true
    belongs_to :account, Account, primary_key: true
    field :enabled, :boolean, default: true

    timestamps(type: :utc_datetime)
  end

  @doc "Links `flag` and `account` with override state `enabled`; a flag deleted meanwhile is a `:feature_flag` error."
  @spec changeset(Flag.t(), Account.t(), boolean()) :: Ecto.Changeset.t()
  def changeset(%Flag{id: flag_id}, %Account{id: account_id}, enabled \\ true)
      when is_boolean(enabled) do
    %__MODULE__{feature_flag_id: flag_id, account_id: account_id, enabled: enabled}
    |> change()
    |> validate_required([:enabled])
    |> foreign_key_constraint(:feature_flag, name: :feature_flag_accounts_feature_flag_id_fkey)
    |> foreign_key_constraint(:account, name: :feature_flag_accounts_account_id_fkey)
  end
end
