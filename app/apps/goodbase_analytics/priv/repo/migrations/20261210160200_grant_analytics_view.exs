defmodule GoodBase.Repo.Migrations.GrantAnalyticsView do
  @moduledoc """
  Gives `analytics:view` to the Admin role of accounts that exist already;
  new accounts get it from `GoodBase.Analytics.Permissions`' default roles,
  and Owner holds the whole catalog.

  Plain SQL rather than `GoodBase.Authorization.grant_to_template_roles/2`,
  which checks the name against the configured catalog: the migration must
  run where the analytics feature is not configured, as in the other apps'
  tests. Roles that gain the grant get a new `lock_version`, so an editor
  opened before the migration reports the role as changed.
  """
  use Ecto.Migration

  def up do
    execute """
    WITH granted AS (
      INSERT INTO role_permissions (id, role_id, permission, inserted_at, updated_at)
      SELECT gen_random_uuid(), r.id, 'analytics:view', now(), now()
      FROM roles r
      WHERE r.template_key = 'admin'
      ON CONFLICT (role_id, permission) DO NOTHING
      RETURNING role_id
    )
    UPDATE roles SET lock_version = lock_version + 1 WHERE id IN (SELECT role_id FROM granted)
    """
  end

  def down do
    execute "DELETE FROM role_permissions WHERE permission = 'analytics:view'"
  end
end
