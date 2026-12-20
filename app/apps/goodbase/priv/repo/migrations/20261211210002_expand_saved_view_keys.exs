defmodule GoodBase.Repo.Migrations.ExpandSavedViewKeys do
  use Ecto.Migration

  def change do
    execute(
      replace_check("^[a-z][a-z0-9_:]{0,62}$"),
      replace_check("^[a-z][a-z_]{0,62}$")
    )
  end

  defp replace_check(pattern) do
    """
    ALTER TABLE saved_views DROP CONSTRAINT saved_views_page_check,
      ADD CONSTRAINT saved_views_page_check CHECK (page ~ '#{pattern}')
    """
  end
end
