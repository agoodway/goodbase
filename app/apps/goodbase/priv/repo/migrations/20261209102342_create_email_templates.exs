defmodule GoodBase.Repo.Migrations.CreateEmailTemplates do
  use Ecto.Migration

  def change do
    # A superadmin's override of one email template. A null part uses the
    # template's built-in default.
    create table(:email_templates, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :key, :string, null: false
      add :subject, :text
      add :html_body, :text
      add :text_body, :text
      add :updated_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)

      # The last part that failed to render at send time and fell back.
      add :last_fallback_at, :utc_datetime
      add :last_fallback_part, :string
      add :last_fallback_code, :string

      timestamps(type: :utc_datetime)
    end

    create unique_index(:email_templates, [:key])
  end
end
