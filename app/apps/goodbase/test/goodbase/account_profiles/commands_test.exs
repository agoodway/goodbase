defmodule GoodBase.AccountProfiles.CommandsTest do
  use GoodBase.DataCase
  alias GoodBase.{AccountProfiles, AccountProfilesFixtures}
  alias GoodBase.AccountProfiles.{Command, Query, Store}

  setup do
    AccountProfilesFixtures.install!()
  end

  test "only fresh superadmins can change profile policy", ctx do
    cmd = %Command{
      action: "set_operation",
      key: "api.operation.pay_invoice",
      value: "deny",
      profile_id: ctx.custom.id
    }

    for scope <- [ctx.admin, ctx.member, ctx.impersonated] do
      assert {:error, :unauthorized} = AccountProfiles.preview(scope, cmd)
    end

    assert {:error, :file_owned} =
             AccountProfiles.preview(ctx.operator, %{
               cmd
               | profile_id: Store.profile(ctx.account.id).id
             })

    assert {:ok, p} = AccountProfiles.preview(ctx.operator, cmd)
    Repo.update!(change(ctx.operator.user, superadmin: false))
    assert {:error, :unauthorized} = AccountProfiles.apply_change(ctx.operator, cmd, p.token)
  end

  test "one failed target rolls back a bulk assignment and audit", ctx do
    cmd = %Command{
      action: "bulk_assign",
      profile_id: ctx.custom.id,
      account_ids: [ctx.account.id, Ecto.UUID.generate()]
    }

    assert {:error, _} = AccountProfiles.preview(ctx.operator, cmd)
    assert Store.profile(ctx.account.id).key == "standard"

    assert {:ok, %{total: 0}} =
             AccountProfiles.query(ctx.operator, %Query{action: "inspect_history"})
  end

  test "reviewing marks only the exact descriptor and profile access is independent", ctx do
    q = %Query{action: "list_operations", unreviewed: true, search: "pay_invoice"}
    assert {:ok, %{total: 2}} = AccountProfiles.query(ctx.operator, q)
    key = "api.operation.pay_invoice"

    for cmd <- [
          %Command{action: "mark_reviewed", key: key},
          %Command{action: "set_operation", profile_id: ctx.custom.id, key: key, value: "deny"},
          %Command{action: "assign", profile_id: ctx.custom.id, account_id: ctx.account.id}
        ] do
      assert {:ok, p} = AccountProfiles.preview(ctx.operator, cmd)
      assert {:ok, _} = AccountProfiles.apply_change(ctx.operator, cmd, p.token)
    end

    assert {:ok, %{total: 1}} = AccountProfiles.query(ctx.operator, q)
    refute AccountProfiles.exposed?(ctx.member, :api, "pay_invoice")
    assert AccountProfiles.exposed?(ctx.member, :mcp, "pay_invoice")

    assert {:ok, %{items: [%{implicit: false}]}} =
             AccountProfiles.query(ctx.operator, %Query{
               action: "list_assignments",
               account_id: ctx.account.id
             })
  end

  test "bulk targets never fall through to installation policy", ctx do
    for action <- ~w(set_operation set_group reset_policy update_alert_policy mark_reviewed) do
      cmd = %Command{
        action: action,
        account_ids: [ctx.account.id],
        key: "api.operation.pay_invoice",
        value: "deny"
      }

      assert {:error, :invalid_target} = AccountProfiles.preview(ctx.operator, cmd)
    end

    cmd = %Command{
      action: "mark_reviewed",
      key: "api.operation.pay_invoice",
      account_id: Ecto.UUID.generate()
    }

    assert {:error, :invalid_target} = AccountProfiles.preview(ctx.operator, cmd)
  end

  test "renaming preserves policy and explicit empty values clear it", ctx do
    cmd = %Command{action: "edit", profile_id: ctx.custom.id}
    policy = %{"api" => "deny"}

    for {edit, expected} <- [
          {%{cmd | values: policy}, policy},
          {%{cmd | label: "New"}, policy},
          {%{cmd | values: %{}}, %{}}
        ] do
      assert {:ok, p} = AccountProfiles.preview(ctx.operator, edit)

      assert {:ok, %{values: ^expected}} =
               AccountProfiles.apply_change(ctx.operator, edit, p.token)
    end
  end

  test "operators can reset an override left invalid by a provider change", ctx do
    Repo.insert!(%GoodBase.AccountProfiles.Override{
      account_id: ctx.account.id,
      key: "retention",
      value: %{"value" => "old"}
    })

    cmd = %Command{action: "reset_override", account_id: ctx.account.id, key: "retention"}

    assert {:ok, %{diffs: [%{before: %{source: :invalid}, after: %{value: 90}}]} = p} =
             AccountProfiles.preview(ctx.operator, cmd)

    assert {:ok, _} = AccountProfiles.apply_change(ctx.operator, cmd, p.token)
  end
end
