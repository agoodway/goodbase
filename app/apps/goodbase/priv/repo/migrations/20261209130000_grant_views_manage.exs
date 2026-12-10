defmodule GoodBase.Repo.Migrations.GrantViewsManage do
  @moduledoc """
  Grants `views:manage` to the Admin roles of existing accounts. New
  accounts receive it from the catalog; Owner holds the whole catalog
  already.
  """
  use Ecto.Migration

  def up do
    :ok = GoodBase.Authorization.grant_to_template_roles("admin", ["views:manage"])
  end

  def down, do: :ok
end
