defmodule GoodBase.Authorization.RuleTest do
  use ExUnit.Case, async: true

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Authorization.Rule

  test "names a scope per channel" do
    assert Rule.new("api", :read, nil) == %Rule{scope: "api:read", permission: nil}
    assert Rule.new("mcp", :write, "members:invite").scope == "mcp:write"

    assert Rule.new("api", :read, nil, superadmin: true) == %Rule{
             scope: "api:read",
             permission: nil,
             superadmin: true
           }
  end

  test "validate!/2 returns the scope kind and permission, or raises naming the label" do
    assert Rule.validate!("access :x", scope: :read, permission: nil) == {:read, nil}
    assert Rule.validate!("access :x", scope: :write, permission: "a:b") == {:write, "a:b"}

    for opts <- [
          [permission: nil],
          [scope: :admin, permission: nil],
          [scope: :read],
          [scope: :read, permission: :all],
          :oops
        ] do
      assert_raise ArgumentError, ~r/access :x/, fn -> Rule.validate!("access :x", opts) end
    end
  end

  test "validate_options!/2 accepts superadmin: true without permission and rejects conflicts" do
    assert Rule.validate_options!("access :x", scope: :read, superadmin: true) ==
             {:read, nil, [superadmin: true]}

    assert Rule.validate_options!("access :x", scope: :write, permission: nil, superadmin: true) ==
             {:write, nil, [superadmin: true]}

    assert Rule.validate_options!("access :x", scope: :read, permission: "a:b") ==
             {:read, "a:b", [superadmin: false]}

    for opts <- [
          [scope: :read, permission: "members:view", superadmin: true],
          [scope: :read, superadmin: "yes"],
          [scope: :read, superadmin: false],
          [scope: :read, permission: nil, extra: true],
          [scope: :read, super_admin: true]
        ] do
      assert_raise ArgumentError, ~r/access :x/, fn ->
        Rule.validate_options!("access :x", opts)
      end
    end
  end

  test "checks the credential's scopes separately from the member's permissions" do
    write = Rule.new("api", :write, "members:invite")

    assert Rule.scope_granted?(write, ["api:write"])
    refute Rule.scope_granted?(write, ["api:read"])

    assert Rule.permitted?(write, %Scope{permissions: MapSet.new(["members:invite"])})
    refute Rule.permitted?(write, %Scope{permissions: MapSet.new(["members:view"])})
    assert Rule.permitted?(write, %Scope{owner?: true})
    assert Rule.permitted?(Rule.new("api", :read, nil), %Scope{})

    superadmin_rule = Rule.new("api", :read, nil, superadmin: true)
    assert Rule.permitted?(superadmin_rule, %Scope{user: %{superadmin: true}})
    refute Rule.permitted?(superadmin_rule, %Scope{user: %{superadmin: false}, owner?: true})
    refute Rule.permitted?(superadmin_rule, %Scope{user: nil, owner?: true})
  end

  test "a superadmin rule rejects impersonated scopes and is not satisfied by account owner?" do
    admin_rule = Rule.new("mcp", :read, nil, superadmin: true)

    assert Rule.permitted?(admin_rule, %Scope{user: %User{superadmin: true}})
    refute Rule.permitted?(admin_rule, %Scope{user: %User{superadmin: false}, owner?: true})
    refute Rule.permitted?(admin_rule, %Scope{owner?: true})
    refute Rule.permitted?(admin_rule, %Scope{})

    impersonated = %Scope{
      user: %User{superadmin: true},
      impersonator: %{user: %User{superadmin: true}}
    }

    refute Rule.permitted?(admin_rule, impersonated)
  end

  test "finds a permission outside the catalog" do
    refute Rule.unknown_permission?(Rule.new("api", :read, "members:view"))
    refute Rule.unknown_permission?(Rule.new("api", :read, nil))
    refute Rule.unknown_permission?(Rule.new("api", :read, nil, superadmin: true))
    assert Rule.unknown_permission?(Rule.new("api", :read, "nope:nope"))
  end
end
