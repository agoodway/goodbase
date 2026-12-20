defmodule GoodBase.Authorization.RoleTemplatesTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.{Authorization, TestEnv}
  alias GoodBase.Authorization.{Catalog, Permission, Role, RoleTemplate}

  def key, do: "billing"
  def name, do: "Billing"

  def permissions,
    do: [
      %Permission{name: "billing:view", description: "View billing", default_roles: [:billing]}
    ]

  test "combines defaults, template grants and later data migrations" do
    template = %RoleTemplate{key: :billing, name: "Billing", permissions: ["account:manage"]}
    TestEnv.put_env_on_exit(:goodbase, :extra_default_roles, billing: [template], disabled: false)
    TestEnv.put_env_on_exit(:goodbase, Authorization, features: [__MODULE__])
    assert :ok = Catalog.validate!()
    account = account_fixture()
    role = Authorization.template_role(account.id, "billing")

    assert Enum.sort(Role.permission_names(Repo.preload(role, :role_permissions))) == [
             "account:manage",
             "billing:view"
           ]

    Authorization.grant_to_template_roles(:billing, ["members:invite"])
    assert "members:invite" in Role.permission_names(Repo.preload(role, :role_permissions))
  end

  test "rejects invalid roles" do
    role = %RoleTemplate{key: :viewer, name: "Viewer"}

    for roles <- [
          [%{role | key: :owner}],
          [role, role],
          [%{role | name: "ADMIN"}],
          [%{role | permissions: ["bad"]}]
        ] do
      TestEnv.put_env_on_exit(:goodbase, Authorization, default_roles: roles)
      assert_raise ArgumentError, &Catalog.validate!/0
    end
  end

  test "accepts configuration maps before app modules are compiled" do
    TestEnv.put_env_on_exit(:goodbase, Authorization,
      default_roles: [%{key: :viewer, name: "Viewer"}]
    )

    assert :ok = Catalog.validate!()
    assert [%RoleTemplate{key: :viewer}] = Catalog.role_templates()
  end
end
