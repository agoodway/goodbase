defmodule GoodBase.Repo.Migrations.CreateSavedViews do
  use Ecto.Migration

  def change do
    create table(:saved_views, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all)
      add :page, :text, null: false
      add :name, :text, null: false
      add :position, :integer, null: false
      add :filters, :map, null: false, default: %{}
      add :columns, {:array, :text}, null: false
      add :sort, :text, null: false
      add :created_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :updated_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:saved_views, :saved_views_page_check,
             check: "page ~ '^[a-z][a-z_]{0,62}$'"
           )

    create constraint(:saved_views, :saved_views_name_check,
             check: "char_length(name) BETWEEN 1 AND 80"
           )

    create constraint(:saved_views, :saved_views_position_check, check: "position >= 0")

    create constraint(:saved_views, :saved_views_filters_check,
             check: "jsonb_typeof(filters) = 'object'"
           )

    create constraint(:saved_views, :saved_views_columns_check,
             check: "cardinality(columns) BETWEEN 1 AND 20"
           )

    create constraint(:saved_views, :saved_views_sort_check, check: "sort <> ''")

    create unique_index(:saved_views, [:account_id, :page, "lower(name)"],
             name: :saved_views_account_name_index,
             where: "user_id IS NULL"
           )

    create unique_index(:saved_views, [:account_id, :page, :user_id, "lower(name)"],
             name: :saved_views_personal_name_index,
             where: "user_id IS NOT NULL"
           )

    create index(:saved_views, [:account_id, :page, :user_id, :position])
    create index(:saved_views, [:user_id])
    create index(:saved_views, [:created_by_id])
    create index(:saved_views, [:updated_by_id])
  end
end
