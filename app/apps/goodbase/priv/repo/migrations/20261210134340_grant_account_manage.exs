defmodule GoodBase.Repo.Migrations.GrantAccountManage do
  @moduledoc """
  Grants `account:manage` to the Admin roles of existing accounts. New
  accounts receive it from the catalog; Owner holds the whole catalog
  already.
  """
  use Ecto.Migration

  def up do
    :ok = GoodBase.Authorization.grant_to_template_roles("admin", ["account:manage"])
  end

  def down, do: :ok
end
