defmodule GoodBase.Authorization.PolicyTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AuthorizationFixtures
  alias GoodBase.{Accounts, Authorization, TestEnv}
  alias GoodBase.MCP.Policy, as: MCPPolicy

  defmodule Allow do
    def authorize(_, _, _), do: :allow
  end

  def authorize(_, "members:assign_roles", _), do: :deny
  def authorize(_, _, :expensive), do: {:deny, :plan_limit_exceeded}
  def authorize(_, _, :forbidden), do: :deny
  def authorize(_, _, _), do: :continue

  test "secondary role assignments and MCP calls respect policy vetoes" do
    TestEnv.put_env_on_exit(:goodbase, Authorization, policies: [__MODULE__])
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    role = Authorization.template_role(account.id, "member")
    assert Authorization.can?(scope, "members:invite")
    refute Authorization.can?(scope, "members:assign_roles")
    email = GoodBase.AccountsFixtures.unique_user_email()
    assert {:error, :unauthorized} = Accounts.invite_user_to_account(scope, email, [role.id])
    refute Accounts.get_user_by_email(email)
    rules = %{"assign" => Authorization.Rule.new("mcp", :write, "members:assign_roles")}
    call = %{"id" => 1, "method" => "tools/call", "params" => %{"name" => "assign"}}
    assert {:error, [%{id: 1}]} = MCPPolicy.authorize_permissions(rules, call, scope)
  end

  test "member-only transactions re-check membership and exclude admin keys" do
    %{user: user, account: account} = member_with_template_role("member")
    scope = account_scope_fixture(user, account)
    assert {:ok, %{account_user: member}} = Authorization.authorize_member(scope)

    assert {:ok, ^member} =
             Authorization.member_transaction(scope, fn resolved ->
               {:ok, resolved.account_user}
             end)

    assert {:error, :unauthorized} =
             Authorization.authorize_member(%{
               scope
               | admin_api_key: %{id: Ecto.UUID.generate(), cross_account: true}
             })

    Repo.delete!(member)
    assert {:error, :unauthorized} = Authorization.member_transaction(scope, fn _ -> flunk() end)
  end

  test "policy can only restrict a real grant" do
    TestEnv.put_env_on_exit(:goodbase, :extra_authorization_policies, allow: Allow)
    TestEnv.put_env_on_exit(:goodbase, Authorization, policies: [__MODULE__])
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    assert Authorization.can?(scope, "account:manage")
    refute Authorization.can?(scope, "account:manage", :expensive)
    assert {:error, :unauthorized} = Authorization.authorize(scope, "account:manage", :forbidden)

    assert {:error, :plan_limit_exceeded} =
             Authorization.permission_transaction(scope, "account:manage", :expensive, fn _ ->
               flunk()
             end)

    Accounts.set_account_status(account, :suspended)
    assert {:error, :unauthorized} = Authorization.authorize(scope, "account:manage")
    %{user: member, account: other} = member_with_template_role("member")
    refute Authorization.can?(account_scope_fixture(member, other), "account:manage")
  end
end
