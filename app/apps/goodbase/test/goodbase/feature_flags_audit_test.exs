defmodule GoodBase.FeatureFlagsAuditTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.{Audit, FeatureFlags, Repo}

  setup do
    previous = Application.get_env(:goodbase, Audit)
    on_exit(fn -> restore(previous) end)

    Application.put_env(:goodbase, Audit,
      api_key: "sk_test",
      base_url: "https://goodaudit.test",
      req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 500, "") end]
    )

    superadmin = superadmin_fixture()
    account = account_fixture()

    %{
      superadmin: superadmin,
      scope: Scope.for_user(superadmin),
      account: account
    }
  end

  defp restore(nil), do: Application.delete_env(:goodbase, Audit)
  defp restore(config), do: Application.put_env(:goodbase, Audit, config)

  defp entries(action \\ nil) do
    Repo.all(
      from r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "audit_deliver",
        order_by: r.started_at,
        select: r.input
    )
    |> Enum.map(& &1["entry"])
    |> Enum.filter(&(is_nil(action) or &1["action"] == action))
  end

  test "records transactional audit entries for every scoped mutation", %{
    superadmin: superadmin,
    scope: scope,
    account: account
  } do
    {:ok, flag} = FeatureFlags.create_flag(scope, %{name: "audited_flag", description: "v1"})

    assert [created] = entries("feature_flag.created")
    assert created["actor_id"] == superadmin.id
    assert created["resource_type"] == "feature_flag"
    assert created["resource_id"] == flag.id
    assert created["metadata"] == %{"name" => "audited_flag", "enabled" => false}

    {:ok, flag} = FeatureFlags.update_flag(scope, flag, %{description: "v2"})

    assert [updated] = entries("feature_flag.updated")
    assert updated["resource_id"] == flag.id
    assert updated["metadata"] == %{"name" => "audited_flag"}

    {:ok, flag} = FeatureFlags.set_enabled(scope, flag, true)

    assert [toggled] = entries("feature_flag.toggled")
    assert toggled["metadata"] == %{"name" => "audited_flag", "enabled" => true}

    {:ok, _} = FeatureFlags.set_account_override(scope, flag, account, false)

    assert [override_set] = entries("feature_flag.account_override_set")

    assert override_set["metadata"] == %{
             "name" => "audited_flag",
             "account_id" => account.id,
             "account_slug" => account.slug,
             "enabled" => false
           }

    :ok = FeatureFlags.remove_account(scope, flag, account.id)

    assert [override_cleared] = entries("feature_flag.account_override_cleared")

    assert override_cleared["metadata"] == %{
             "name" => "audited_flag",
             "account_id" => account.id
           }

    {:ok, _} = FeatureFlags.set_account_override(scope, flag, account, true)
    {:ok, 1} = FeatureFlags.clear_account_overrides(scope, flag)

    assert [all_cleared] = entries("feature_flag.account_overrides_cleared")

    assert all_cleared["metadata"] == %{
             "name" => "audited_flag",
             "cleared_count" => 1
           }

    {:ok, _} = FeatureFlags.delete_flag(scope, flag)

    assert [deleted] = entries("feature_flag.deleted")
    assert deleted["resource_id"] == flag.id
    assert deleted["metadata"] == %{"name" => "audited_flag"}
  end

  test "no-op deletes and failed mutations enqueue zero audit entries", %{
    scope: scope,
    account: account
  } do
    assert {:error, %Ecto.Changeset{}} = FeatureFlags.create_flag(scope, %{name: "INVALID"})
    assert entries() == []

    {:ok, flag} = FeatureFlags.create_flag(scope, %{name: "noop_flag"})
    initial_count = length(entries())

    :ok = FeatureFlags.remove_account(scope, flag, account.id)
    assert length(entries()) == initial_count

    assert {:ok, 0} = FeatureFlags.clear_account_overrides(scope, flag)
    assert length(entries()) == initial_count

    {:ok, _} = FeatureFlags.delete_flag(scope, flag)
    after_delete = length(entries())

    assert {:error, %Ecto.Changeset{}} = FeatureFlags.delete_flag(scope, flag)
    assert length(entries()) == after_delete
  end

  test "unscoped mutations do not enqueue audit entries", %{account: account} do
    {:ok, flag} = FeatureFlags.create_flag(%{name: "unscoped_flag"})
    {:ok, flag} = FeatureFlags.set_enabled(flag, true)
    {:ok, _} = FeatureFlags.set_account_override(flag, account, false)
    :ok = FeatureFlags.remove_account(flag, account.id)
    {:ok, _} = FeatureFlags.delete_flag(flag)

    assert entries() == []
  end

  test "audit entry is dropped when outer transaction rolls back", %{scope: scope} do
    {:error, :boom} =
      Repo.transact(fn ->
        {:ok, _flag} = FeatureFlags.create_flag(scope, %{name: "rolled_back_flag"})
        {:error, :boom}
      end)

    assert entries() == []
    assert {:error, :not_found} = FeatureFlags.get_flag_by_name("rolled_back_flag")
  end

  test "records audit entries for user, group, and rollout mutations", %{scope: scope} do
    target_user = user_fixture()
    {:ok, flag} = FeatureFlags.create_flag(scope, %{name: "audited_p2_flag"})

    {:ok, _} = FeatureFlags.set_user_override(scope, flag, target_user, true)

    assert [user_set] = entries("feature_flag.user_override_set")

    assert user_set["metadata"] == %{
             "name" => "audited_p2_flag",
             "user_id" => target_user.id,
             "user_email" => target_user.email,
             "enabled" => true
           }

    :ok = FeatureFlags.remove_user_override(scope, flag, target_user.id)

    assert [user_cleared] = entries("feature_flag.user_override_cleared")

    assert user_cleared["metadata"] == %{
             "name" => "audited_p2_flag",
             "user_id" => target_user.id
           }

    :ok = FeatureFlags.remove_user_override(scope, flag, target_user.id)
    assert length(entries("feature_flag.user_override_cleared")) == 1

    {:ok, _} = FeatureFlags.set_group_override(scope, flag, "superadmins", false)

    assert [group_set] = entries("feature_flag.group_override_set")

    assert group_set["metadata"] == %{
             "name" => "audited_p2_flag",
             "group_key" => "superadmins",
             "enabled" => false
           }

    :ok = FeatureFlags.remove_group_override(scope, flag, "superadmins")

    assert [group_cleared] = entries("feature_flag.group_override_cleared")

    assert group_cleared["metadata"] == %{
             "name" => "audited_p2_flag",
             "group_key" => "superadmins"
           }

    :ok = FeatureFlags.remove_group_override(scope, flag, "superadmins")
    assert length(entries("feature_flag.group_override_cleared")) == 1

    {:ok, flag} = FeatureFlags.set_rollout(scope, flag, :accounts, 2_500)

    assert [rollout_set] = entries("feature_flag.rollout_updated")

    assert rollout_set["metadata"] == %{
             "name" => "audited_p2_flag",
             "rollout_type" => "accounts",
             "rollout_basis_points" => 2_500
           }

    {:ok, _flag} = FeatureFlags.clear_rollout(scope, flag)

    rollout_entries = entries("feature_flag.rollout_updated")
    assert length(rollout_entries) == 2

    assert Enum.any?(rollout_entries, fn entry ->
             entry["metadata"] == %{
               "name" => "audited_p2_flag",
               "rollout_type" => "none",
               "rollout_basis_points" => nil
             }
           end)
  end
end
