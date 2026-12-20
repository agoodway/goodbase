defmodule GoodBase.AccountProfiles.Profile do
  @moduledoc "Last reviewed profile snapshot, including orphaned definitions."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "account_profiles" do
    field :key, :string
    field :label, :string
    field :ownership, :string, default: "custom"
    field :state, :string, default: "active"
    field :values, :map, default: %{}
    field :generation, :integer, default: 0
    field :revision, :integer, default: 1
    timestamps(type: :utc_datetime_usec)
  end
end
