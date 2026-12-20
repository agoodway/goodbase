defmodule GoodBase.Templates.Override do
  @moduledoc """
  A superadmin's replacement for one or more parts of a template. Parts are
  stored as a string-keyed JSONB map in `parts`; any part absent or `nil` uses
  the template's built-in default. The `last_fallback_*` fields record the last
  part that failed to render at runtime.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias GoodBase.Accounts.User

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "templates" do
    field :key, :string
    field :parts, :map, default: %{}
    belongs_to :account, GoodBase.Accounts.Account
    belongs_to :updated_by, User
    field :last_fallback_at, :utc_datetime
    field :last_fallback_part, :string
    field :last_fallback_code, :string

    timestamps(type: :utc_datetime)
  end

  @doc "Reads a part from `override.parts` by atom or string name, or `nil`."
  @spec part(t() | nil, atom() | String.t()) :: String.t() | nil
  def part(nil, _name), do: nil

  def part(%__MODULE__{parts: parts}, name) when is_map(parts) do
    case Map.get(parts, to_string(name)) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  @doc "Returns a changeset updating `parts` on `override`."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(override, attrs) do
    override
    |> cast(attrs, [:parts])
    |> validate_required([:key])
    |> unique_constraint(:key, name: :templates_global_key_index)
    |> unique_constraint(:key, name: :templates_account_key_index)
  end
end
