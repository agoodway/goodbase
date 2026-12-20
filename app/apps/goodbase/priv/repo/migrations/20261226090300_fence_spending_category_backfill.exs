defmodule GoodBase.Repo.Migrations.FenceSpendingCategoryBackfill do
  use Ecto.Migration

  def change do
    create table(:spending_category_fence, primary_key: false) do
      add :installation, :boolean, primary_key: true, default: true
      add :approval_id, references(:data_migration_approvals)
      add :journal_revision, :bigint, null: false, default: 0
      add :expected_revision, :bigint
    end

    create constraint(:spending_category_fence, :singleton_spending_fence,
             check: "installation AND ((approval_id IS NULL) = (expected_revision IS NULL))"
           )

    execute "INSERT INTO spending_category_fence DEFAULT VALUES",
            "DELETE FROM spending_category_fence"

    execute """
            CREATE FUNCTION advance_spending_journal_revision() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
              UPDATE spending_category_fence SET journal_revision = journal_revision + 1;
              RETURN NULL;
            END
            $$
            """,
            "DROP FUNCTION advance_spending_journal_revision()"

    execute """
            CREATE TRIGGER spending_journal_revision AFTER INSERT OR UPDATE OR DELETE ON spending_journal
            FOR EACH ROW EXECUTE FUNCTION advance_spending_journal_revision()
            """,
            "DROP TRIGGER spending_journal_revision ON spending_journal"
  end
end
