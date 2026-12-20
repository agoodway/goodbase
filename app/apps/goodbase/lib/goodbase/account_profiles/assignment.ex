defmodule GoodBase.AccountProfiles.Assignment do
  @moduledoc "Explicit profile selection. Absence follows the active default."
  use Ecto.Schema
  @primary_key {:account_id, :binary_id, autogenerate: false}
  schema "account_profile_assignments" do
    field :profile_id, :binary_id
    field :revision, :integer, default: 1
    timestamps(type: :utc_datetime_usec)
  end
end
