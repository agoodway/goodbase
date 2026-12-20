defmodule GoodBase.Repo.Migrations.GrantFilesPermissions do
  @moduledoc """
  Grants `files:view`, `files:upload`, `files:delete`, and `files:manage` to
  the template roles of existing accounts. New accounts receive them from the
  catalog; Owner holds the whole catalog already.
  """
  use Ecto.Migration

  def up do
    :ok =
      GoodBase.Authorization.grant_to_template_roles(
        "admin",
        ["files:view", "files:upload", "files:delete", "files:manage"]
      )

    :ok =
      GoodBase.Authorization.grant_to_template_roles(
        "member",
        ["files:view", "files:upload", "files:delete"]
      )
  end

  def down, do: :ok
end
