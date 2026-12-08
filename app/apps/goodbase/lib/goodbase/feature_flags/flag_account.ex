defmodule GoodBase.FeatureFlags.FlagAccount do
  @moduledoc """
  An account a flag is on for, whatever the flag's global state.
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

    timestamps(type: :utc_datetime, updated_at: false)
  end

  @doc "Links `flag` and `account`; a flag deleted meanwhile is a `:feature_flag` error."
  @spec changeset(Flag.t(), Account.t()) :: Ecto.Changeset.t()
  def changeset(%Flag{id: flag_id}, %Account{id: account_id}) do
    %__MODULE__{feature_flag_id: flag_id, account_id: account_id}
    |> change()
    |> foreign_key_constraint(:feature_flag, name: :feature_flag_accounts_feature_flag_id_fkey)
    |> foreign_key_constraint(:account, name: :feature_flag_accounts_account_id_fkey)
  end
end
