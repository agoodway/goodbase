defmodule GoodBase.Repo.Migrations.ConvertAccountUserRoles do
  @moduledoc """
  Converts the `account_users.role` enum into roles and assignments, then drops
  the column. The statements use literal names instead of the live catalog so
  the migration keeps meaning what it meant when it was written.
  """
  use Ecto.Migration

  @doc """
  The data conversion statements, in the order they run. Each is safe to run
  again: it only fills in what is missing.
  """
  @spec conversion_sql() :: [String.t()]
  def conversion_sql do
    [
      # 1. The three roles, for accounts that lack them.
      """
      INSERT INTO roles (id, account_id, name, description, template_key, lock_version, inserted_at, updated_at)
      SELECT gen_random_uuid(), a.id, t.name, t.description, t.key, 1, now(), now()
      FROM accounts a
      CROSS JOIN (VALUES ('owner', 'Owner', 'Full access to the account'),
                         ('admin', 'Admin', 'Manages users and roles'),
                         ('member', 'Member', 'Standard access')) AS t(key, name, description)
      WHERE NOT EXISTS (SELECT 1 FROM roles r WHERE r.account_id = a.id AND r.template_key = t.key)
      """,
      # 2. Grants for Admin and Member roles that have none.
      """
      INSERT INTO role_permissions (id, role_id, permission, inserted_at, updated_at)
      SELECT gen_random_uuid(), r.id, p.name, now(), now()
      FROM roles r
      JOIN (VALUES ('admin', 'members:view'), ('admin', 'members:invite'), ('admin', 'members:remove'),
                   ('admin', 'members:assign_roles'), ('admin', 'roles:view'), ('admin', 'roles:manage'),
                   ('member', 'members:view')) AS p(key, name) ON p.key = r.template_key
      WHERE NOT EXISTS (SELECT 1 FROM role_permissions rp WHERE rp.role_id = r.id)
      """,
      # 3. Each membership without roles gets the role matching its enum value.
      """
      INSERT INTO account_user_roles (id, account_id, account_user_id, role_id, inserted_at)
      SELECT gen_random_uuid(), au.account_id, au.id, r.id, now()
      FROM account_users au
      JOIN roles r ON r.account_id = au.account_id AND r.template_key = au.role
      WHERE NOT EXISTS (SELECT 1 FROM account_user_roles x WHERE x.account_user_id = au.id)
      """,
      # 4. Accounts with members but no owner: promote the oldest admin, else the oldest member.
      """
      INSERT INTO account_user_roles (id, account_id, account_user_id, role_id, inserted_at)
      SELECT gen_random_uuid(), pick.account_id, pick.id, o.id, now()
      FROM (SELECT DISTINCT ON (au.account_id) au.id, au.account_id
            FROM account_users au
            ORDER BY au.account_id, (au.role = 'admin') DESC, au.inserted_at, au.id) pick
      JOIN roles o ON o.account_id = pick.account_id AND o.template_key = 'owner'
      WHERE NOT EXISTS (SELECT 1 FROM account_user_roles x WHERE x.role_id = o.id)
      """
    ]
  end

  def up do
    Enum.each(conversion_sql(), &execute/1)

    alter table(:account_users) do
      remove :role
    end
  end

  def down do
    alter table(:account_users) do
      add :role, :string, null: false, default: "member"
    end

    # The highest template role held wins: owner, then admin, then member.
    execute("""
    UPDATE account_users au
    SET role = best.template_key
    FROM (SELECT DISTINCT ON (aur.account_user_id) aur.account_user_id, r.template_key
          FROM account_user_roles aur
          JOIN roles r ON r.id = aur.role_id
          WHERE r.template_key IN ('owner', 'admin', 'member')
          ORDER BY aur.account_user_id,
                   CASE r.template_key WHEN 'owner' THEN 0 WHEN 'admin' THEN 1 ELSE 2 END) best
    WHERE best.account_user_id = au.id
    """)
  end
end
