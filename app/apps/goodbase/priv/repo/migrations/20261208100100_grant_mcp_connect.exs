defmodule GoodBase.Repo.Migrations.GrantMcpConnect do
  @moduledoc """
  Grants `mcp:connect` to the Admin and Member roles of existing accounts. New
  accounts receive it from the catalog; Owner holds the whole catalog already.
  """
  use Ecto.Migration

  def up do
    :ok = GoodBase.Authorization.grant_to_template_roles("admin", ["mcp:connect"])
    :ok = GoodBase.Authorization.grant_to_template_roles("member", ["mcp:connect"])
  end

  def down, do: :ok
end
