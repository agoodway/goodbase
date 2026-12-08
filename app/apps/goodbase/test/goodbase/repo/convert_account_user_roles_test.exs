defmodule GoodBase.Repo.ConvertAccountUserRolesTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  @file_name "20261207220100_convert_account_user_roles.exs"
  @admin_grants ~w(members:view members:invite members:remove members:assign_roles roles:view roles:manage)

  setup do
    migration = load_migration()

    # The column is gone once the migration has run; put it back inside the
    # sandbox transaction, where the DDL rolls back with the test.
    Repo.query!("ALTER TABLE account_users ADD COLUMN role varchar NOT NULL DEFAULT 'member'")
    %{migration: migration}
  end

  defp load_migration do
    module = GoodBase.Repo.Migrations.ConvertAccountUserRoles

    if Code.ensure_loaded?(module) do
      module
    else
      path = Application.app_dir(:goodbase, "priv/repo/migrations") |> Path.join(@file_name)
      [{module, _}] = Code.require_file(path)
      module
    end
  end

  defp convert(migration) do
    Enum.each(migration.conversion_sql(), &Repo.query!/1)
  end

  # An account as it was before roles existed: no roles, no assignments.
  # `members` is a list of {enum_value, inserted_at}.
  defp legacy_account(members) do
    account_id = Ecto.UUID.generate()
    now = DateTime.utc_now(:second)

    Repo.insert_all("accounts", [
      %{
        id: Ecto.UUID.dump!(account_id),
        name: "Legacy #{System.unique_integer([:positive])}",
        slug: "legacy-#{System.unique_integer([:positive])}",
        status: "active",
        inserted_at: now,
        updated_at: now
      }
    ])

    ids =
      for {role, inserted_at} <- members do
        user = user_fixture()
        id = Ecto.UUID.generate()

        Repo.insert_all("account_users", [
          %{
            id: Ecto.UUID.dump!(id),
            account_id: Ecto.UUID.dump!(account_id),
            user_id: Ecto.UUID.dump!(user.id),
            inserted_at: inserted_at,
            updated_at: inserted_at
          }
        ])

        Repo.query!("UPDATE account_users SET role = $1 WHERE id = $2", [
          role,
          Ecto.UUID.dump!(id)
        ])

        id
      end

    {account_id, ids}
  end

  defp role_keys(account_user_id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT r.template_key FROM account_user_roles aur
        JOIN roles r ON r.id = aur.role_id
        WHERE aur.account_user_id = $1 ORDER BY r.template_key
        """,
        [Ecto.UUID.dump!(account_user_id)]
      )

    List.flatten(rows)
  end

  defp count(table) do
    %{rows: [[n]]} = Repo.query!("SELECT count(*) FROM #{table}")
    n
  end

  defp at(days), do: DateTime.add(~U[2026-01-01 00:00:00Z], days, :day)

  test "creates the three roles with the six admin grants and one member grant", %{
    migration: migration
  } do
    {account_id, _} = legacy_account([{"member", at(0)}])
    convert(migration)

    %{rows: roles} =
      Repo.query!(
        "SELECT template_key, name, description FROM roles WHERE account_id = $1 ORDER BY template_key",
        [Ecto.UUID.dump!(account_id)]
      )

    assert roles == [
             ["admin", "Admin", "Manages users and roles"],
             ["member", "Member", "Standard access"],
             ["owner", "Owner", "Full access to the account"]
           ]

    grants = fn key ->
      %{rows: rows} =
        Repo.query!(
          """
          SELECT rp.permission FROM role_permissions rp JOIN roles r ON r.id = rp.role_id
          WHERE r.account_id = $1 AND r.template_key = $2 ORDER BY rp.permission
          """,
          [Ecto.UUID.dump!(account_id), key]
        )

      List.flatten(rows)
    end

    assert grants.("admin") == Enum.sort(@admin_grants)
    assert grants.("member") == ["members:view"]
    assert grants.("owner") == []
  end

  test "gives each membership the role matching its enum value", %{migration: migration} do
    {_, [owner, admin, member]} =
      legacy_account([{"owner", at(0)}, {"admin", at(1)}, {"member", at(2)}])

    convert(migration)

    assert role_keys(owner) == ["owner"]
    assert role_keys(admin) == ["admin"]
    assert role_keys(member) == ["member"]
  end

  test "promotes the oldest admin of an account with no owner, keeping their Admin role", %{
    migration: migration
  } do
    {_, [member, late_admin, early_admin]} =
      legacy_account([{"member", at(0)}, {"admin", at(5)}, {"admin", at(2)}])

    convert(migration)

    assert role_keys(early_admin) == ["admin", "owner"]
    assert role_keys(late_admin) == ["admin"]
    assert role_keys(member) == ["member"]
  end

  test "promotes the oldest member when there is no admin", %{migration: migration} do
    {_, [late, early]} = legacy_account([{"member", at(5)}, {"member", at(1)}])

    convert(migration)

    assert role_keys(early) == ["member", "owner"]
    assert role_keys(late) == ["member"]
  end

  test "leaves an account with no members without an owner", %{migration: migration} do
    {account_id, []} = legacy_account([])
    convert(migration)

    %{rows: [[holders]]} =
      Repo.query!(
        """
        SELECT count(*) FROM account_user_roles aur JOIN roles r ON r.id = aur.role_id
        WHERE r.account_id = $1
        """,
        [Ecto.UUID.dump!(account_id)]
      )

    assert holders == 0
  end

  test "leaves an account that already has roles and assignments unchanged", %{
    migration: migration
  } do
    account = account_fixture()
    account_user_fixture(user_fixture(), account, :owner)
    account_user_fixture(user_fixture(), account, :member)

    before = Enum.map(~w(roles role_permissions account_user_roles), &count/1)
    convert(migration)
    assert Enum.map(~w(roles role_permissions account_user_roles), &count/1) == before
  end

  test "running it twice changes nothing more", %{migration: migration} do
    legacy_account([{"member", at(0)}, {"admin", at(1)}])
    legacy_account([{"member", at(0)}])

    convert(migration)
    after_first = Enum.map(~w(roles role_permissions account_user_roles), &count/1)
    convert(migration)
    assert Enum.map(~w(roles role_permissions account_user_roles), &count/1) == after_first
  end
end
