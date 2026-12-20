defmodule GoodBase.Plugins.Installation do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:plugin_id, :string, autogenerate: false}
  schema "plugin_installations" do
    field :account_id, Ecto.UUID, virtual: true
    field :mode, Ecto.Enum, values: [:account, :managed, :installation]

    field :status, Ecto.Enum,
      values: [:active, :disabled, :blocked, :interrupted, :removed, :scoped]

    field :enabled, :boolean, default: false
    field :generation, Ecto.UUID
    field :revision, :integer, default: 0
    field :contract_id, :string
    field :settings_version, :integer
    field :capabilities, {:array, :string}, default: []
    field :settings, :map, default: %{}
    field :secret_refs, :map, default: %{}, redact: true
    timestamps(type: :utc_datetime_usec)
  end
end
