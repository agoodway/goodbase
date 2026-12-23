defmodule GoodBase.Repo.Migrations.GrantPaymentsBillingView do
  @moduledoc """
  Grants `billing:view` to the Admin role of accounts that already exist when
  `:goodbase_payments` is enabled; newly created accounts inherit it from
  `GoodBase.Payments.Permissions` default roles, and Owner holds the full
  catalog.

  Uses plain SQL rather than `GoodBase.Authorization.grant_to_template_roles/2`
  so the migration runs cleanly even in environments where payments permissions
  are not registered at migration time. Increments `roles.lock_version` for
  updated roles.
  """
  use Ecto.Migration

  def up do
    execute """
    WITH granted AS (
      INSERT INTO role_permissions (id, role_id, permission, inserted_at, updated_at)
      SELECT gen_random_uuid(), r.id, 'billing:view', now(), now()
      FROM roles r
      WHERE r.template_key = 'admin'
      ON CONFLICT (role_id, permission) DO NOTHING
      RETURNING role_id
    )
    UPDATE roles SET lock_version = lock_version + 1 WHERE id IN (SELECT role_id FROM granted)
    """
  end

  def down do
    execute "DELETE FROM role_permissions WHERE permission = 'billing:view'"
  end
end
