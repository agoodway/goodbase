defmodule GoodBase.AccountProfiles.Override do
  @moduledoc "A global, profile or account value wrapped as a JSON object."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "account_profile_overrides" do
    field :account_id, :binary_id
    field :profile_id, :binary_id
    field :key, :string
    field :value, :map
    field :reason, :string, redact: true
    field :actor_id, :binary_id
    field :internal, :boolean, default: false
    field :expires_at, :utc_datetime_usec
    field :revision, :integer, default: 1
    timestamps(type: :utc_datetime_usec)
  end
end
