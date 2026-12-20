defmodule GoodBase.AccountProfiles.ProjectionTest do
  use GoodBase.DataCase
  alias GoodBase.{AccountProfiles, AccountProfilesFixtures}
  alias GoodBase.AccountProfiles.{Command, Query}

  test "account reads never expose internal exception metadata or another tenant" do
    %{account: a, operator: op, member: m, other: other} = AccountProfilesFixtures.install!()

    cmd = %Command{
      action: "set_temporary",
      account_id: a.id,
      key: "exports",
      value: 250_000,
      reason: "Secret",
      internal: true,
      expires_at: DateTime.add(DateTime.utc_now(), 300)
    }

    assert {:ok, p} = AccountProfiles.preview(op, cmd)
    assert {:ok, _} = AccountProfiles.apply_change(op, cmd, p.token)

    assert {:ok, %{total: 0}} =
             AccountProfiles.query(m, %Query{action: "list_visible_expirations"})

    q = %Query{action: "read_effective_profile", key: cmd.key}
    assert {:ok, %{items: [%{value: 250_000}]} = data} = AccountProfiles.query(m, q)
    refute Jason.encode!(data) =~ ~r/Secret|temporary|source|expires_at/
    assert {:error, :unauthorized} = AccountProfiles.query(m, %{q | account_id: other.id})
    assert {:error, :unauthorized} = AccountProfiles.query(m, %Query{action: "list_overrides"})
  end

  test "operator queries require an existing account" do
    ctx = AccountProfilesFixtures.install!()

    assert {:error, :not_found} =
             AccountProfiles.query(ctx.operator, %Query{
               action: "read_effective_profile",
               account_id: Ecto.UUID.generate()
             })
  end

  test "history only includes the caller's windows" do
    ctx = AccountProfilesFixtures.install!()

    for {id, units} <- [{ctx.account.id, 4}, {ctx.other.id, 9}] do
      assert {:ok, _} = GoodBase.Usage.consume(id, "exports", units, "a")
    end

    assert {:ok, %{items: [%{current: 4}], total: 1}} =
             AccountProfiles.query(ctx.member, %Query{action: "read_usage_history"})
  end

  test "account reads recheck membership, service status and generation" do
    ctx = AccountProfilesFixtures.install!()
    q = %Query{action: "read_effective_profile", key: "exports"}
    assert {:ok, _} = AccountProfiles.query(ctx.member, q)
    Repo.update!(change(ctx.member.account_user, locked_at: DateTime.utc_now()))
    assert {:error, :unauthorized} = AccountProfiles.query(ctx.member, q)

    service =
      Repo.insert!(%GoodBase.Accounts.ServiceAccount{
        account_id: ctx.account.id,
        creator_id: ctx.admin.user.id,
        name: "Reader",
        purpose: "Reporting",
        reason: "Read profile"
      })

    unbound = %GoodBase.Accounts.Scope{account: ctx.account, service_account: service}
    assert {:error, :unauthorized} = AccountProfiles.query(unbound, q)

    scope = %{
      unbound
      | service_credential: %{
          kind: :api_key,
          id: Ecto.UUID.generate(),
          oauth_client_id: nil,
          scopes: ["api:read"]
        }
    }

    assert {:ok, _} = AccountProfiles.query(scope, q)
    rotated = Repo.update!(change(service, generation: 2))
    assert {:error, :unauthorized} = AccountProfiles.query(scope, q)
    Repo.update!(change(rotated, status: :suspended))
    assert {:error, :unauthorized} = AccountProfiles.query(%{scope | service_account: rotated}, q)
  end
end
