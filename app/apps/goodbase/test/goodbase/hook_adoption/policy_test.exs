defmodule GoodBase.HookAdoption.PolicyTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AuthorizationFixtures

  alias GoodBase.{Authorization, Hooks, TestEnv}
  alias GoodBase.Authorization.{Policy, RolePermission, Rule}
  alias GoodBase.Hooks.{Handler, Runtime}
  alias GoodBase.HooksFixtures.{Domain, FakeActivation, FakeAdmission, RecordingCallback}
  alias GoodBase.MCP.Policy, as: MCPPolicy

  @permission "account:manage"

  defmodule Allow do
    def authorize(_, permission, resource) do
      send(self(), {:allow, permission, resource})
      :allow
    end
  end

  def authorize(_, _, :blocked), do: :deny
  def authorize(_, _, {:limited, id}), do: {:deny, {:limit, id}}

  def authorize(_, permission, resource) do
    send(self(), {:continue, permission, resource})
    :continue
  end

  def handlers do
    [
      %Handler{
        key: "authorization.policy.check",
        kind: :check,
        version: 1,
        id: "cap",
        callback: RecordingCallback
      }
    ]
  end

  setup do
    previous = Hooks.runtime()
    on_exit(fn -> :persistent_term.put(Hooks, previous) end)
    %{user: user, account: account} = member_with_template_role("owner")
    %{scope: account_scope_fixture(user, account)}
  end

  defp legacy do
    TestEnv.put_env_on_exit(:goodbase, :extra_authorization_policies,
      allow: Allow,
      disabled: false
    )

    TestEnv.put_env_on_exit(
      :goodbase,
      Authorization,
      Application.get_env(:goodbase, Authorization, [])
    )

    TestEnv.merge_keyword_env(:goodbase, Authorization, policies: [__MODULE__])
    Policy.validate!()
  end

  defp native do
    TestEnv.put_env_on_exit(:goodbase, :extra_hook_sources, policy: [Policy] -- Hooks.sources())
    TestEnv.put_env_on_exit(:goodbase, :extra_hook_providers, cap: __MODULE__)
    Hooks.validate!()
  end

  defp write(scope, resource \\ nil) do
    Authorization.permission_transaction(scope, @permission, resource, fn _ ->
      flunk("unexpected write")
    end)
  end

  test "legacy resource vetoes stop dispatch and native vetoes preserve their reasons under lock",
       %{scope: scope} do
    legacy()
    native()
    assert {:error, :unauthorized} = write(scope, :blocked)
    assert {:error, {:limit, 17}} = write(scope, {:limited, 17})
    refute_received {:called, _, _, _, _}
    assert_received {:allow, @permission, :blocked}
    assert_received {:allow, @permission, {:limited, 17}}

    RecordingCallback.script("cap", {:error, {:product, :quota}})
    assert {:error, {:product, :quota}} = write(scope, :private)
    assert_receive {:allow, @permission, :private}
    assert_receive {:continue, @permission, :private}
    assert_receive {:called, _, %{context: %{scope: ^scope}}, data, true}
    assert data == %{"permission" => @permission}
    refute_received {:called, _, _, _, _}
    refute Authorization.can?(scope, @permission)
    refute Rule.permitted?(Rule.new("api", :write, @permission), scope)
    rules = %{"manage" => Rule.new("mcp", :write, @permission)}
    call = %{"id" => 1, "method" => "tools/call", "params" => %{"name" => "manage"}}
    assert {:error, [%{id: 1}]} = MCPPolicy.authorize_permissions(rules, call, scope)
  end

  test "custom caps and revoked role grants stop writes before any policy", %{scope: owner} do
    %{user: user, account: account, role: role} =
      member_with_custom_role(permissions: [@permission])

    member = account_scope_fixture(user, account)

    {:ok, capped} =
      Authorization.set_account_permissions(owner.account, :custom, ["members:view"])

    Repo.delete!(Repo.get_by!(RolePermission, role_id: role.id, permission: @permission))
    legacy()
    native()

    for {stale, target} <- [{owner, capped}, {member, account}] do
      refute Authorization.can?(account_scope_fixture(stale.user, target), @permission)
      assert {:error, :unauthorized} = write(stale)
      refute_received {:allow, _, _}
      refute_received {:called, _, _, _, _}
      assert Authorization.can?(stale, @permission)
      assert_received {:allow, @permission, nil}
      assert_received {:called, _, _, _, false}
    end
  end

  test "re-entering permission checks denies the nested call and exceptions release the guard", %{
    scope: scope
  } do
    native()

    RecordingCallback.script("cap", fn _, _ ->
      if Authorization.can?(scope, @permission), do: :ok, else: {:error, :recursive}
    end)

    assert {:error, :recursive} = write(scope)
    assert_received {:called, _, _, _, true}
    refute_received {:called, _, _, _, _}
    RecordingCallback.script("cap", fn _, _ -> raise "failed policy" end)
    assert_raise RuntimeError, "failed policy", fn -> Authorization.can?(scope, @permission) end
    RecordingCallback.script("cap", :ok)
    assert Authorization.can?(scope, @permission)
  end

  test "invalid native decisions never advance a granted write", %{scope: scope} do
    native()
    RecordingCallback.script("cap", :allow)
    assert {:error, %Hooks.Error{code: :invalid_return}} = write(scope)
    refute Authorization.can?(scope, @permission)
  end

  test "policies cannot acquire plugin activation locks while authorizing management" do
    handler = %{hd(handlers()) | owner: {:plugin, "acme.policy"}}

    assert_raise ArgumentError, ~r/unapproved owner/, fn ->
      Runtime.build!(
        sources: [Policy],
        admission: {FakeAdmission, [handler]},
        activation: {FakeActivation, self()}
      )
    end
  end

  test "a conflicting host slot fails before a legacy policy runs", %{scope: scope} do
    legacy()
    Process.put(:handlers, [%{hd(handlers()) | id: "policy.authorize.slot_0"}])
    rt = Runtime.build!(sources: [Policy], providers: [Domain])
    :persistent_term.put(Hooks, rt)

    assert_raise ArgumentError, ~r/slot_0 overlaps policy slot 0 .*Allow.authorize/, fn ->
      Authorization.can?(scope, @permission)
    end

    refute_received {:allow, _, _}
    refute_received {:called, _, _, _, _}
  end
end
