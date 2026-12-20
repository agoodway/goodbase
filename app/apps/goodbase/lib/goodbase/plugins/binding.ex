defmodule GoodBase.Plugins.Binding do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, Ecto.UUID, autogenerate: true}
  schema "plugin_bindings" do
    field :mode, Ecto.Enum, values: [:account, :managed, :installation], default: :account
    field :source_generation, Ecto.UUID
    field :account_id, Ecto.UUID
    field :plugin_id, :string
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
