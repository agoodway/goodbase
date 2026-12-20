defmodule GoodBase.Settings.Override do
  @moduledoc """
  A superadmin's value for one setting. `value` holds it as
  `%{"value" => value}`, since a jsonb column maps to an Ecto map.
  """
  use Ecto.Schema

  alias GoodBase.Accounts.User

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_settings" do
    field :key, :string
    field :value, :map
    belongs_to :updated_by, User

    timestamps(type: :utc_datetime)
  end
end
