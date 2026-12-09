defmodule GoodBase.Repo.Migrations.GrantMembersImpersonate do
  @moduledoc """
  Grants `members:impersonate` to the Admin roles of existing accounts. New
  accounts receive it from the catalog; Owner holds the whole catalog
  already.
  """
  use Ecto.Migration

  def up do
    :ok = GoodBase.Authorization.grant_to_template_roles("admin", ["members:impersonate"])
  end

  def down, do: :ok
end
