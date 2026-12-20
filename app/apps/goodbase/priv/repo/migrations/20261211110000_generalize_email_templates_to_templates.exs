defmodule GoodBase.Repo.Migrations.GeneralizeEmailTemplatesToTemplates do
  use Ecto.Migration

  def up do
    create table(:templates, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :key, :string, null: false
      add :parts, :map, null: false, default: %{}
      add :updated_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :last_fallback_at, :utc_datetime
      add :last_fallback_part, :string
      add :last_fallback_code, :string

      timestamps(type: :utc_datetime)
    end

    create unique_index(:templates, [:key])

    execute """
    INSERT INTO templates (
      id,
      key,
      parts,
      updated_by_id,
      last_fallback_at,
      last_fallback_part,
      last_fallback_code,
      inserted_at,
      updated_at
    )
    SELECT
      id,
      key,
      jsonb_strip_nulls(
        jsonb_build_object(
          'subject', subject,
          'text_body', text_body,
          'html_body', html_body
        )
      ),
      updated_by_id,
      last_fallback_at,
      last_fallback_part,
      last_fallback_code,
      inserted_at,
      updated_at
    FROM email_templates
    ON CONFLICT (key) DO NOTHING
    """
  end

  def down do
    drop table(:templates)
  end
end
