defmodule GoodBase.PgRest.TestPublicItem do
  @moduledoc false

  use Ecto.Schema

  use GoodBase.PgRest.Resource,
    account_scoped: false,
    permissions: [read: nil]

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "gb_rest_test_public_items" do
    field :label, :string
    timestamps(type: :utc_datetime)
  end
end
