defmodule GoodBase.Authorization.RuleTest do
  use ExUnit.Case, async: true

  alias GoodBase.Accounts.{Account, Scope, ServiceAccount, User}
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

    assert Rule.validate_options!(
             "access :x",
             scope: :read,
             permission: "a:b",
             cross_account: true
           ) ==
             {:read, "a:b", [superadmin: false, cross_account: true]}

    for opts <- [
          [scope: :read, permission: "members:view", superadmin: true],
          [scope: :read, superadmin: true, cross_account: true],
          [scope: :read, permission: "a:b", cross_account: "yes"],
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

  test "validate_options!/2 accepts superadmin_login: true with a scope and nothing else" do
    assert Rule.validate_options!("access :x", scope: :read, superadmin_login: true) ==
             {:read, nil, [superadmin_login: true]}

    for extra <- [
          [permission: nil],
          [permission: "a:b"],
          [superadmin: true],
          [cross_account: true],
          [user_scoped: true],
          [service_account: false]
        ] do
      assert_raise ArgumentError, ~r/access :x/, fn ->
        Rule.validate_options!("access :x", [scope: :read, superadmin_login: true] ++ extra)
      end
    end
  end

  test "a superadmin login rule admits only a superadmin acting as themselves" do
    rule = Rule.new("api", :read, nil, superadmin_login: true)
    scope = %Scope{user: %User{superadmin: true}}
    assert Rule.permitted?(rule, scope)

    for refused <- [
          %Scope{user: %User{superadmin: false}, owner?: true},
          %Scope{},
          %{scope | impersonator: %{}},
          %{scope | admin_api_key: %{id: "k", cross_account: true}},
          %{scope | service_account: %ServiceAccount{}}
        ] do
      refute Rule.permitted?(rule, refused)
    end
  end

  test "validate_options!/2 accepts user_scoped: true without permission and rejects conflicts" do
    assert Rule.validate_options!("access :x", scope: :read, user_scoped: true) ==
             {:read, nil, [superadmin: false, user_scoped: true]}

    assert Rule.validate_options!("access :x", scope: :write, permission: nil, user_scoped: true) ==
             {:write, nil, [superadmin: false, user_scoped: true]}

    for opts <- [
          [scope: :read, superadmin: true, user_scoped: true],
          [scope: :read, cross_account: true, user_scoped: true],
          [scope: :read, permission: "members:view", user_scoped: true],
          [scope: :read, user_scoped: "yes"],
          [scope: :read, user_scoped: false]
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

    assert Rule.permitted?(write, %Scope{
             owner?: true,
             permissions: MapSet.new(["members:invite"])
           })

    refute Rule.permitted?(write, %Scope{owner?: true, permissions: MapSet.new(["members:view"])})
    assert Rule.permitted?(Rule.new("api", :read, nil), %Scope{})

    superadmin_rule = Rule.new("api", :read, nil, superadmin: true)
    assert Rule.permitted?(superadmin_rule, %Scope{user: %{superadmin: true}})
    refute Rule.permitted?(superadmin_rule, %Scope{user: %{superadmin: true}, impersonator: %{}})
    refute Rule.permitted?(superadmin_rule, %Scope{user: %{superadmin: false}, owner?: true})
    refute Rule.permitted?(superadmin_rule, %Scope{user: nil, owner?: true})

    cross_rule = Rule.new("api", :read, "files:view", cross_account: true)
    plain_nil_rule = Rule.new("api", :read, nil)

    install_only_scope = %Scope{
      user: %{superadmin: true},
      admin_api_key: %{id: "k1", cross_account: false}
    }

    cross_scope = %Scope{
      user: %{superadmin: true},
      account: %{id: "a1"},
      admin_api_key: %{id: "k2", cross_account: true}
    }

    assert Rule.permitted?(superadmin_rule, install_only_scope)
    refute Rule.permitted?(plain_nil_rule, install_only_scope)
    refute Rule.permitted?(plain_nil_rule, cross_scope)
    refute Rule.permitted?(cross_rule, install_only_scope)
    assert Rule.permitted?(cross_rule, cross_scope)
    refute Rule.permitted?(cross_rule, %{cross_scope | account: nil})
  end

  describe "service accounts" do
    defp service_scope(permissions) do
      %Scope{
        account: %Account{id: "a"},
        service_account: %ServiceAccount{id: "s", account_id: "a"},
        service_credential: %{kind: :api_key, id: "c", oauth_client_id: nil, scopes: []},
        permissions: MapSet.new(permissions)
      }
    end

    test "pass a rule with a permission they hold, unless it refuses them" do
      scope = service_scope(["files:view"])

      assert Rule.permitted?(Rule.new("api", :read, "files:view"), scope)
      refute Rule.permitted?(Rule.new("api", :read, "files:upload"), scope)

      refute Rule.permitted?(
               Rule.new("api", :read, "files:view", service_account: false),
               scope
             )
    end

    test "fail a rule without a permission unless it accepts them" do
      scope = service_scope(["files:view"])

      refute Rule.permitted?(Rule.new("api", :read, nil), scope)
      refute Rule.permitted?(%Rule{scope: "api:read", permission: nil}, scope)
      refute Rule.permitted?(Rule.new("api", :read, nil, user_scoped: true), scope)
      assert Rule.permitted?(Rule.new("api", :read, nil, service_account: true), scope)
    end

    test "never pass a superadmin rule" do
      scope = %{service_scope([]) | user: %User{superadmin: true}}
      refute Rule.permitted?(Rule.new("api", :read, nil, superadmin: true), scope)

      refute Rule.permitted?(Rule.new("api", :read, nil, superadmin: true), service_scope([]))
    end

    test "mixed and unbound identities pass nothing" do
      scope = service_scope(["files:view"])

      for mixed <- [
            %{scope | execution: %{}},
            %{scope | user: %User{}},
            %{scope | service_account: nil},
            %{scope | service_credential: nil},
            %{scope | owner?: true}
          ],
          rule <- [
            Rule.new("api", :read, "files:view"),
            Rule.new("api", :read, nil, service_account: true)
          ] do
        refute Rule.permitted?(rule, mixed)
      end
    end

    test "a person passes a rule whatever it says about service accounts" do
      scope = %Scope{user: %User{}, permissions: MapSet.new(["files:view"])}

      for accepts <- [true, false] do
        assert Rule.permitted?(
                 Rule.new("api", :read, "files:view", service_account: accepts),
                 scope
               )

        assert Rule.permitted?(Rule.new("api", :read, nil, service_account: accepts), scope)
      end
    end

    test "are declared with a literal boolean, never on a superadmin rule" do
      assert Rule.validate_options!("access :x",
               scope: :read,
               permission: nil,
               service_account: true
             ) == {:read, nil, [superadmin: false, service_account: true]}

      assert {:read, "a:b", [superadmin: false, service_account: false]} =
               Rule.validate_options!("access :x",
                 scope: :read,
                 permission: "a:b",
                 service_account: false
               )

      for opts <- [
            [scope: :read, permission: "a:b", service_account: "yes"],
            [scope: :read, superadmin: true, service_account: true]
          ] do
        assert_raise ArgumentError, ~r/access :x/, fn ->
          Rule.validate_options!("access :x", opts)
        end
      end
    end

    test "accepts_service_account?/1 reads the declaration" do
      assert Rule.accepts_service_account?(Rule.new("api", :read, "files:view"))
      refute Rule.accepts_service_account?(Rule.new("api", :read, nil))
      assert Rule.accepts_service_account?(Rule.new("api", :read, nil, service_account: true))
    end
  end

  test "finds a permission outside the catalog" do
    refute Rule.unknown_permission?(Rule.new("api", :read, "members:view"))
    refute Rule.unknown_permission?(Rule.new("api", :read, nil))
    refute Rule.unknown_permission?(Rule.new("api", :read, nil, superadmin: true))
    assert Rule.unknown_permission?(Rule.new("api", :read, "nope:nope"))
  end
end
