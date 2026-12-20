defmodule GoodBase.AdminApiKeysTest do
  # Sync because audit tests toggle Application env for GoodBase.Audit.
  use GoodBase.DataCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures

  alias GoodBase.{Accounts, Audit, Authorization, Repo}
  alias GoodBase.Accounts.{AdminApiKey, Scope}

  setup do
    previous_audit = Application.get_env(:goodbase, Audit)
    on_exit(fn -> restore_audit(previous_audit) end)

    superadmin = superadmin_fixture()
    %{superadmin: superadmin, scope: Scope.for_user(superadmin)}
  end

  defp restore_audit(nil), do: Application.delete_env(:goodbase, Audit)
  defp restore_audit(config), do: Application.put_env(:goodbase, Audit, config)

  defp enable_audit do
    Application.put_env(:goodbase, Audit,
      api_key: "ga_test_key",
      base_url: "https://goodaudit.test",
      req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end]
    )
  end

  defp audit_entries(action) do
    Repo.all(
      from r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "audit_deliver",
        order_by: r.started_at,
        select: r.input
    )
    |> Enum.map(& &1["entry"])
    |> Enum.filter(&(&1["action"] == action))
  end

  describe "Authorization with cross-account admin key scope" do
    test "authorizes catalog permissions without membership and rechecks revocation/demotion/expiry/status",
         %{superadmin: superadmin, scope: scope} do
      account = account_fixture(%{name: "Target Co"})

      {:ok, {install_key, _}} =
        Accounts.create_admin_key(scope, %{name: "Install only", cross_account: false})

      {:ok, {cross_key, cross_token}} =
        Accounts.create_admin_key(scope, %{
          name: "Cross",
          scopes: ["api:read", "api:write"],
          cross_account: true
        })

      install_scope = %{Scope.for_admin_api_key(superadmin, install_key) | account: account}
      assert {:error, :unauthorized} = Authorization.authorize(install_scope, "account:manage")

      cross_scope =
        superadmin
        |> Scope.for_admin_api_key(cross_key)
        |> Scope.with_admin_account(account)

      assert cross_scope.account_user == nil
      assert cross_scope.owner? == false
      assert Authorization.can?(cross_scope, "account:manage")

      assert {:ok, %{account_user: nil, owner?: false}} =
               Authorization.authorize(cross_scope, "account:manage")

      # Guarded write succeeds and records audit metadata without token.
      enable_audit()

      assert {:ok, updated} =
               Accounts.update_account_settings(cross_scope, %{"time_zone" => "America/Chicago"})

      assert updated.time_zone == "America/Chicago"

      assert [audit] = audit_entries("account.settings_updated")
      assert audit["actor_id"] == superadmin.id
      assert audit["external_tenant_id"] == account.id

      assert audit["metadata"]["admin_api_key"] == %{
               "api_key_id" => cross_key.id,
               "issuer_user_id" => superadmin.id,
               "target_account_id" => account.id,
               "cross_account" => true
             }

      refute Jason.encode!(audit) =~ cross_token

      # Suspending the account fails authorization on the pre-built scope.
      suspended = Repo.update!(Ecto.Changeset.change(account, status: :suspended))
      assert {:error, :unauthorized} = Authorization.authorize(cross_scope, "account:manage")

      assert {:error, :unauthorized} =
               Accounts.update_account_settings(cross_scope, %{"time_zone" => "Etc/UTC"})

      Repo.update!(Ecto.Changeset.change(suspended, status: :active))
      assert {:ok, _} = Authorization.authorize(cross_scope, "account:manage")

      # Cross-account admin keys bypass a target account's :custom permission allowlist,
      # even when an account owner is blocked from the same permission.
      owner = user_fixture()
      account_user_fixture(owner, account, :owner)
      assert {:ok, _} = Authorization.set_account_permissions(account, :custom, [], scope: scope)
      {:ok, owner_scope} = Authorization.load_scope(Scope.for_user(owner), account)
      refute Authorization.can?(owner_scope, "account:manage")
      assert {:error, :unauthorized} = Authorization.authorize(owner_scope, "account:manage")

      assert Authorization.can?(cross_scope, "account:manage")
      assert {:ok, _} = Authorization.authorize(cross_scope, "account:manage")

      assert {:ok, %{time_zone: "America/Denver"}} =
               Accounts.update_account_settings(cross_scope, %{"time_zone" => "America/Denver"})

      # Revoking the key between auth and write fails the guarded transaction.
      {:ok, _} = Accounts.revoke_admin_key(scope, cross_key.id)
      assert {:error, :unauthorized} = Authorization.authorize(cross_scope, "account:manage")

      assert {:error, :unauthorized} =
               Accounts.update_account_settings(cross_scope, %{"time_zone" => "Etc/UTC"})

      {expiring, _} = admin_api_key_fixture(superadmin, cross_account: true)

      expiring_scope =
        superadmin |> Scope.for_admin_api_key(expiring) |> Scope.with_admin_account(account)

      assert {:ok, _} = Authorization.authorize(expiring_scope, "account:manage")
      past = DateTime.add(DateTime.utc_now(), -1)
      Repo.update!(Ecto.Changeset.change(expiring, expires_at: past))
      assert {:error, :unauthorized} = Authorization.authorize(expiring_scope, "account:manage")

      assert {:error, :unauthorized} =
               Accounts.update_account_settings(expiring_scope, %{"time_zone" => "Etc/UTC"})

      # Demoting the user between auth and write also fails on a fresh key.
      {:ok, {cross_key2, _}} =
        Accounts.create_admin_key(scope, %{
          name: "Cross 2",
          scopes: ["api:read", "api:write"],
          cross_account: true
        })

      cross_scope2 =
        superadmin
        |> Scope.for_admin_api_key(cross_key2)
        |> Scope.with_admin_account(account)

      {:ok, _} = Accounts.set_superadmin(superadmin, false)

      assert {:error, :unauthorized} =
               Accounts.update_account_settings(cross_scope2, %{"time_zone" => "Etc/UTC"})
    end
  end

  describe "admin keys" do
    test "expire in 30 days by default and show their token once", ctx do
      enable_audit()

      assert {:ok, {%AdminApiKey{} = key, token}} =
               Accounts.create_admin_key(ctx.scope, %{name: "Deploys"})

      assert "sk_adm_" <> random = token
      assert byte_size(random) == 43
      assert key.admin_user_id == ctx.superadmin.id
      assert key.scopes == ["api:read"]
      refute key.cross_account
      assert DateTime.diff(key.expires_at, DateTime.utc_now(), :day) in 29..30
      assert String.starts_with?(token, key.token_prefix)
      refute inspect(key) =~ key.token_hash

      assert {:ok, verified} = Accounts.verify_admin_key(token)
      assert verified.id == key.id
      assert verified.admin_user.id == ctx.superadmin.id

      assert [entry] = audit_entries("admin_api_key.created")
      assert entry["actor_id"] == ctx.superadmin.id
      assert entry["resource_id"] == key.id
      refute inspect(entry) =~ token
      refute inspect(entry) =~ key.token_hash
    end

    test "need a name, known scopes and a future expiry", ctx do
      past = DateTime.add(DateTime.utc_now(), -1)

      for {field, value} <- [
            name: "",
            # One grapheme of seven code points each.
            name: String.duplicate("\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}", 60),
            name: "a\0b",
            name: "a\xFF",
            scopes: [],
            scopes: nil,
            scopes: ["nope:read"],
            scopes: ["mcp:read"],
            scopes: ["api:read", "mcp:write"],
            expires_at: nil,
            expires_at: past
          ] do
        attrs = Map.put(%{name: "Key"}, field, value)
        assert {:error, changeset} = Accounts.create_admin_key(ctx.scope, attrs)
        assert Keyword.has_key?(changeset.errors, field)
      end
    end

    test "take neither owner, status nor token from the caller, and always keep a scope", ctx do
      other = superadmin_fixture()
      forged = %{name: "Key", admin_user_id: other.id, status: :revoked, token_hash: "chosen"}
      assert {:ok, {key, token}} = Accounts.create_admin_key(ctx.scope, forged)
      assert key.admin_user_id == ctx.superadmin.id
      assert {:ok, %{status: :active}} = Accounts.verify_admin_key(token)

      assert_raise Ecto.ConstraintError, ~r/admin_api_keys_scopes_non_empty/, fn ->
        Repo.update!(Ecto.Changeset.change(key, scopes: []))
      end
    end

    test "belong to a live superadmin session", ctx do
      {key, _} = admin_api_key_fixture(ctx.superadmin)
      demoted = superadmin_fixture()
      stale = Scope.for_user(demoted)
      {:ok, _} = Accounts.set_superadmin(demoted, false)
      {:ok, unconfirmed} = Accounts.set_superadmin(unconfirmed_user_fixture(), true)

      assert {:error, :unauthorized} =
               Accounts.create_admin_key(Scope.for_user(unconfirmed), %{name: "Key"})

      for scope <- [
            nil,
            Scope.for_user(user_fixture()),
            stale,
            %{ctx.scope | impersonator: %{}},
            Scope.for_admin_api_key(ctx.superadmin, key)
          ] do
        assert {:error, :unauthorized} = Accounts.create_admin_key(scope, %{name: "Key"})
        assert {:error, _} = Accounts.revoke_admin_key(scope, key)
        assert [] = Accounts.list_admin_keys(scope)
        assert {:error, _} = Accounts.get_admin_key(scope, key.id)
      end

      assert Repo.reload!(key).status == :active
    end

    test "are listed, fetched and revoked only by their owner", ctx do
      {key, token} = admin_api_key_fixture(ctx.superadmin)
      {other, _} = admin_api_key_fixture()

      assert [%{id: id}] = Accounts.list_admin_keys(ctx.scope)
      assert id == key.id
      assert {:ok, %{id: ^id}} = Accounts.get_admin_key(ctx.scope, id)

      for missing <- [other.id, Ecto.UUID.generate(), "nope"] do
        assert {:error, :not_found} = Accounts.get_admin_key(ctx.scope, missing)
        assert {:error, :not_found} = Accounts.revoke_admin_key(ctx.scope, missing)
      end

      enable_audit()
      assert {:ok, revoked} = Accounts.revoke_admin_key(ctx.scope, key)
      assert revoked.status == :revoked
      assert revoked.revoked_at
      assert {:error, :token_revoked} = Accounts.verify_admin_key(token)
      assert {:ok, again} = Accounts.revoke_admin_key(ctx.scope, id)
      assert again.revoked_at == revoked.revoked_at
      assert [entry] = audit_entries("admin_api_key.revoked")
      assert entry["actor_id"] == ctx.superadmin.id
      assert entry["resource_id"] == key.id
      refute inspect(entry) =~ token
    end

    test "end with their owner's superadmin flag", ctx do
      keys =
        for cross <- [false, true],
            do: admin_api_key_fixture(ctx.superadmin, cross_account: cross)

      {other, _} = admin_api_key_fixture()

      {:ok, _} = Accounts.set_superadmin(ctx.superadmin, false)

      for {key, _} <- keys do
        assert %{status: :revoked, revoked_at: %DateTime{}} = Repo.reload!(key)
      end

      assert Repo.reload!(other).status == :active

      {:ok, _} = Accounts.set_superadmin(ctx.superadmin, true)

      for {_, token} <- keys,
          do: assert({:error, :token_revoked} = Accounts.verify_admin_key(token))
    end

    test "with cross_account act in an account until revoked", ctx do
      account = account_fixture()
      {key, _} = admin_api_key_fixture(ctx.superadmin, cross_account: true)

      loaded =
        ctx.superadmin |> Scope.for_admin_api_key(key) |> Scope.with_admin_account(account)

      assert {:ok, :done} =
               Authorization.permission_transaction(loaded, "files:view", fn _ ->
                 {:ok, :done}
               end)

      {:ok, _} = Accounts.revoke_admin_key(ctx.scope, key)

      assert {:error, :unauthorized} =
               Authorization.permission_transaction(loaded, "files:view", fn _ -> flunk() end)

      {single, _} = admin_api_key_fixture(ctx.superadmin)
      scope = %{Scope.for_admin_api_key(ctx.superadmin, single) | account: account}
      assert {:error, :unauthorized} = Authorization.authorize(scope, "files:view")
    end
  end
end
