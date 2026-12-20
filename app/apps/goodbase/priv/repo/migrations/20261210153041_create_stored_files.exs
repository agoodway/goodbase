defmodule GoodBase.Repo.Migrations.CreateStoredFiles do
  @moduledoc """
  Creates the `stored_files` table that tracks managed uploads across cloud
  (S3, R2, Tigris, custom S3-compatible), local disk, and test memory backends.
  """
  use Ecto.Migration

  def change do
    create table(:stored_files, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all)
      add :uploaded_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :uploader, :string, null: false
      add :status, :string, null: false, default: "pending"
      add :storage_provider, :string, null: false
      add :bucket, :string
      add :storage_key, :string, null: false
      add :filename, :string, null: false
      add :content_type, :string, null: false
      add :byte_size, :bigint, null: false, default: 0
      add :etag, :string
      add :checksum_sha256, :string
      add :visibility, :string, null: false, default: "private"
      add :variants, :map, null: false, default: %{}
      add :metadata, :map, null: false, default: %{}
      add :confirmed_at, :utc_datetime
      add :deleted_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create constraint(:stored_files, :stored_files_status_valid,
             check: "status IN ('pending', 'ready', 'deleted')"
           )

    create constraint(:stored_files, :stored_files_visibility_valid,
             check: "visibility IN ('private', 'public')"
           )

    create constraint(:stored_files, :stored_files_byte_size_non_negative,
             check: "byte_size >= 0"
           )

    create unique_index(
             :stored_files,
             ["storage_provider", "COALESCE(bucket, '')", "storage_key"],
             name: :stored_files_provider_bucket_key_index
           )

    create index(:stored_files, [:account_id, :status, :inserted_at])
    create index(:stored_files, [:account_id, :uploader, :status])
    create index(:stored_files, [:status, :inserted_at])
    create index(:stored_files, [:status, :deleted_at])
  end
end
