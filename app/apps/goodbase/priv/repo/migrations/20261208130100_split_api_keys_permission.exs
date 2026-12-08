defmodule GoodBase.Repo.Migrations.SplitApiKeysPermission do
  @moduledoc """
  Splits `api_keys:manage` in two:

    * `api_keys:use` - create your own keys and call the API with them. Every
      role that held `api_keys:manage` holds this instead, so nobody loses or
      gains anything.
    * `api_keys:manage` - see and revoke every member's keys. The Admin role
      of existing accounts receives it; Owner holds the whole catalog.

  Roles that changed get a new `lock_version`, so an editor opened before
  this migration reports the role as changed instead of dropping the grant.
  """
  use Ecto.Migration

  def up do
    execute """
    UPDATE roles SET lock_version = lock_version + 1
    WHERE id IN (SELECT role_id FROM role_permissions WHERE permission = 'api_keys:manage')
    """

    execute """
    UPDATE role_permissions SET permission = 'api_keys:use', updated_at = now()
    WHERE permission = 'api_keys:manage'
    """

    flush()

    :ok = GoodBase.Authorization.grant_to_template_roles("admin", ["api_keys:manage"])
  end

  def down do
    execute "DELETE FROM role_permissions WHERE permission = 'api_keys:manage'"

    execute """
    UPDATE role_permissions SET permission = 'api_keys:manage', updated_at = now()
    WHERE permission = 'api_keys:use'
    """
  end
end
