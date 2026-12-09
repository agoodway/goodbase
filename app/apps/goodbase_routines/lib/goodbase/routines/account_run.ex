defmodule GoodBase.Routines.AccountRun do
  @moduledoc """
  Records which account and user started a pgflow run.
  """
  use Ecto.Schema

  alias GoodBase.Accounts.{Account, User}

  @type t :: %__MODULE__{}

  @primary_key {:run_id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  schema "account_flow_runs" do
    belongs_to :account, Account
    belongs_to :user, User

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
