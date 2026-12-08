defmodule GoodBase.Authorization.RuleTest do
  use ExUnit.Case, async: true

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization.Rule

  test "names a scope per channel" do
    assert Rule.new("api", :read, nil) == %Rule{scope: "api:read", permission: nil}
    assert Rule.new("mcp", :write, "members:invite").scope == "mcp:write"
  end

  test "validate!/2 returns the scope kind and permission, or raises naming the label" do
    assert Rule.validate!("access :x", scope: :read, permission: nil) == {:read, nil}
    assert Rule.validate!("access :x", scope: :write, permission: "a:b") == {:write, "a:b"}

    for opts <- [[permission: nil], [scope: :admin, permission: nil], [scope: :read], :oops] do
      assert_raise ArgumentError, ~r/access :x/, fn -> Rule.validate!("access :x", opts) end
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
  end

  test "finds a permission outside the catalog" do
    refute Rule.unknown_permission?(Rule.new("api", :read, "members:view"))
    refute Rule.unknown_permission?(Rule.new("api", :read, nil))
    assert Rule.unknown_permission?(Rule.new("api", :read, "nope:nope"))
  end
end
