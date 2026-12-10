defmodule GoodBase.PgRest.TestProject do
  @moduledoc false

  use Ecto.Schema

  use GoodBase.PgRest.Resource,
    permissions: [
      read: "pgrest_test:view",
      create: "pgrest_test:create",
      update: "pgrest_test:manage",
      delete: "pgrest_test:manage"
    ]

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "gb_rest_test_projects" do
    field :name, :string
    belongs_to :account, GoodBase.Accounts.Account
    has_many :tasks, GoodBase.PgRest.TestTask, foreign_key: :project_id

    timestamps(type: :utc_datetime)
  end
end
