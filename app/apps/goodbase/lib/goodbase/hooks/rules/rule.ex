defmodule GoodBase.Hooks.RuleEngine.Rule do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "hook_rules" do
    field :account_id, :binary_id
    field :hook_key, :string
    field :hook_version, :integer
    field :kind, :string
    field :priority, :integer
    field :definition, :map, redact: true
    field :bindings, :map, default: %{}
    field :enabled, :boolean, default: false
    field :revision, :integer, default: 1
    timestamps(type: :utc_datetime_usec)
  end
end
