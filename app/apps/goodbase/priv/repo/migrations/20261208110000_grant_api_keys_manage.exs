defmodule GoodBase.Repo.Migrations.GrantApiKeysManage do
  @moduledoc """
  Grants `api_keys:manage` to the Admin and Member roles of existing accounts.
  New accounts receive it from the catalog; Owner holds the whole catalog
  already.
  """
  use Ecto.Migration

  def up do
    :ok = GoodBase.Authorization.grant_to_template_roles("admin", ["api_keys:manage"])
    :ok = GoodBase.Authorization.grant_to_template_roles("member", ["api_keys:manage"])
  end

  def down, do: :ok
end
