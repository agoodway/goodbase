defmodule GoodBase.AccountProfiles.PreviewTest do
  use GoodBase.DataCase
  alias GoodBase.{AccountProfiles, AccountProfilesFixtures, AccountsFixtures}
  alias GoodBase.AccountProfiles.{Command, Input, Override, Query}

  test "global seat previews use live membership counts and include empty accounts" do
    ctx = AccountProfilesFixtures.install!()
    cmd = %Command{action: "set_global", key: "seats", value: 1}
    assert {:ok, preview} = AccountProfiles.preview(ctx.operator, cmd)
    warnings = Map.new(preview.diffs, &{&1.account_id, &1.warnings})
    assert :over_limit in Map.fetch!(warnings, ctx.account.id)
    refute :over_limit in Map.fetch!(warnings, ctx.other.id)
  end

  test "expiration invalidates preview even when underlying restriction is unchanged" do
    %{account: a, operator: op} = AccountProfilesFixtures.install!()

    row =
      Repo.insert!(%Override{
        account_id: a.id,
        key: "api",
        value: %{"value" => "allow"},
        expires_at: DateTime.add(DateTime.utc_now(), 20)
      })

    cmd = %Command{
      action: "set_permanent",
      account_id: a.id,
      key: "exports",
      value: 150_000,
      reason: "Expansion"
    }

    assert {:ok, p} = AccountProfiles.preview(op, cmd)
    assert Repo.aggregate(Override, :count) == 1
    Repo.update!(change(row, expires_at: DateTime.add(DateTime.utc_now(), -1)))
    assert {:error, :stale_preview} = AccountProfiles.apply_change(op, cmd, p.token)
    assert {:ok, p} = AccountProfiles.preview(op, cmd)
    assert {:ok, _} = AccountProfiles.apply_change(op, cmd, p.token)
    assert {:error, :stale_preview} = AccountProfiles.apply_change(op, cmd, p.token)
    assert {:ok, %{total: 1}} = AccountProfiles.query(op, %Query{action: "inspect_history"})
  end

  test "a replacement preview cannot be applied after the original expires" do
    %{account: a, operator: op} = AccountProfilesFixtures.install!()
    now = DateTime.utc_now()

    row =
      Repo.insert!(%Override{
        account_id: a.id,
        key: "api",
        value: %{"value" => "deny"},
        expires_at: DateTime.add(now, 60)
      })

    cmd = %Command{
      action: "replace_temporary",
      account_id: a.id,
      key: "api",
      value: "allow",
      expires_at: DateTime.add(now, 120),
      reason: "review"
    }

    assert {:ok, preview} = AccountProfiles.preview(op, cmd)
    Repo.update!(change(row, expires_at: DateTime.add(now, -1)))
    assert {:error, :stale_preview} = AccountProfiles.apply_change(op, cmd, preview.token)
  end

  test "temporary fallback compares with the permanent exception before the underlying profile" do
    %{account: a, operator: op} = AccountProfilesFixtures.install!()
    Repo.insert!(%Override{account_id: a.id, key: "exports", value: %{"value" => 125}})

    cmd = %Command{
      action: "set_temporary",
      account_id: a.id,
      key: "exports",
      value: 125,
      expires_at: DateTime.add(DateTime.utc_now(), 120),
      reason: "review"
    }

    assert {:ok, preview} = AccountProfiles.preview(op, cmd)
    assert :redundant_override in preview.warnings
    assert [%{fallback: %{value: 125, source: :permanent}}] = preview.diffs
  end

  test "a profile command cannot narrow the preview by including an account ID" do
    ctx = AccountProfilesFixtures.install!()

    command = %Command{
      action: "edit",
      profile_id: ctx.custom.id,
      account_id: ctx.other.id,
      values: %{"api" => "deny"}
    }

    assert {:error, :invalid_target} = AccountProfiles.preview(ctx.operator, command)
  end

  test "second precision UTC expirations work through the external input contract" do
    ctx = AccountProfilesFixtures.install!()
    iso = DateTime.utc_now(:second) |> DateTime.add(600) |> DateTime.to_iso8601()

    {:ok, cmd} =
      Input.command(%{
        "action" => "set_temporary",
        "key" => "exports",
        "value" => 25,
        "account_id" => ctx.account.id,
        "reason" => "Maintenance",
        "expires_at" => iso
      })

    assert {:ok, p} = AccountProfiles.preview(ctx.operator, cmd)
    assert {:ok, _} = AccountProfiles.apply_change(ctx.operator, cmd, p.token)
  end

  test "a global preview binds every page to the same proposal" do
    %{operator: operator} = AccountProfilesFixtures.install!()
    for _ <- 1..3, do: AccountsFixtures.account_fixture()
    cmd = %Command{action: "set_global", key: "api", value: "deny"}
    assert {:ok, first} = AccountProfiles.preview(operator, cmd)
    assert {:ok, second} = AccountProfiles.preview(operator, %{cmd | page: 2})
    assert first.total > 50
    assert length(first.diffs) == 50
    assert second.diffs != []
    assert first.token == second.token
    assert MapSet.disjoint?(MapSet.new(first.diffs), MapSet.new(second.diffs))
    assert {:ok, _} = AccountProfiles.apply_change(operator, cmd, second.token)
  end

  test "global limit previews include live reservations and consumed units", _ do
    ctx = AccountProfilesFixtures.install!()
    id = ctx.account.id
    assert {:ok, _} = GoodBase.Usage.consume(id, "usage.api", 3, "debit")
    assert {:ok, _} = GoodBase.Usage.reserve(id, "usage.api", 2, "hold")
    cmd = %Command{action: "set_global", key: "usage.api", value: 4}
    assert {:ok, p} = AccountProfiles.preview(ctx.operator, cmd)
    assert Enum.any?(p.diffs, &(&1.account_id == id and :over_limit in &1.warnings))
    assert {:ok, %{warnings: []}} = AccountProfiles.preview(ctx.operator, %{cmd | value: 5})
  end
end
