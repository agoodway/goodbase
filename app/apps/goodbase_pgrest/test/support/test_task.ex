defmodule GoodBase.PgRest.TestTask do
  @moduledoc false

  use Ecto.Schema

  use GoodBase.PgRest.Resource,
    permissions: [
      read: "pgrest_test:view",
      create: "pgrest_test:create",
      update: "pgrest_test:manage",
      delete: "pgrest_test:manage"
    ]

  import Ecto.Changeset
  import Ecto.Query

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "gb_rest_test_tasks" do
    field :title, :string
    field :status, :string, default: "open"
    field :secret_note, :string, redact: true
    field :deleted_at, :utc_datetime

    belongs_to :project, GoodBase.PgRest.TestProject
    belongs_to :account, GoodBase.Accounts.Account

    timestamps(type: :utc_datetime)
  end

  @impl PgRest.Resource
  def scope(query, _context), do: where(query, [t], is_nil(t.deleted_at))

  @impl PgRest.Resource
  def changeset(task, params, _context) do
    task
    |> cast(params, [:title, :status, :project_id], force_changes: true)
    |> validate_required([:title])
  end
end
