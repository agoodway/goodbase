defmodule GoodBase.Search.Repo.Migrations.GuardSearchTombstones do
  use Ecto.Migration

  def up do
    create index(:search_documents, [:active_version_id])

    execute "ALTER FUNCTION goodbase_search_invalidate(text, text, text) STRICT"

    execute """
    CREATE FUNCTION goodbase_search_clear_active_version() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      NEW.active_version_id := NULL;
      RETURN NEW;
    END
    $$
    """

    execute """
    CREATE TRIGGER goodbase_search_clear_active_version
    BEFORE UPDATE OF deleted ON search_documents
    FOR EACH ROW WHEN (NEW.deleted AND NEW.active_version_id IS NOT NULL)
    EXECUTE FUNCTION goodbase_search_clear_active_version()
    """

    execute "UPDATE search_documents SET active_version_id = NULL WHERE deleted AND active_version_id IS NOT NULL"
  end

  def down do
    execute "DROP TRIGGER goodbase_search_clear_active_version ON search_documents"
    execute "DROP FUNCTION goodbase_search_clear_active_version()"
    execute "ALTER FUNCTION goodbase_search_invalidate(text, text, text) CALLED ON NULL INPUT"
    drop index(:search_documents, [:active_version_id])
  end
end
