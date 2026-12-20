defmodule GoodBase.AuditTest do
  # Not async: the tests turn audit logging on in the application env.
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.{Accounts, Audit, Authorization}
  alias GoodBase.Audit.DeliverJob

  setup do
    previous = Application.get_env(:goodbase, Audit)
    on_exit(fn -> restore(previous) end)

    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :owner)
    %{account: account, user: user, scope: account_scope_fixture(user, account)}
  end

  defp restore(nil), do: Application.delete_env(:goodbase, Audit)
  defp restore(config), do: Application.put_env(:goodbase, Audit, config)

  # `plug` answers GoodAudit's requests in place of the network.
  defp enable(plug \\ fn conn -> Plug.Conn.send_resp(conn, 500, "") end) do
    Application.put_env(:goodbase, Audit,
      api_key: "sk_test",
      base_url: "https://goodaudit.test",
      req_options: [plug: plug]
    )
  end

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

  describe "log/4" do
    test "does nothing until configured", %{scope: scope} do
      Application.delete_env(:goodbase, Audit)

      assert :ok = Audit.log(scope, "thing.done", {"thing", 1})
      assert entries() == []
    end

    test "enqueues an entry with actor, tenant, resource and request info", ctx do
      enable()
      Audit.put_request_info(source_ip: "203.0.113.9", user_agent: "")

      assert :ok =
               Audit.log(ctx.scope, "invoice.voided", {"invoice", 42},
                 outcome: :failure,
                 metadata: %{"number" => "INV-7"}
               )

      assert [entry] = entries()

      assert %{
               "actor_id" => user_id,
               "external_tenant_id" => account_id,
               "action" => "invoice.voided",
               "resource_type" => "invoice",
               "resource_id" => "42",
               "outcome" => "failure",
               "metadata" => %{"number" => "INV-7"},
               "source_ip" => "203.0.113.9",
               "timestamp" => timestamp
             } = entry

      assert user_id == ctx.user.id
      assert account_id == ctx.account.id
      assert {:ok, _, 0} = DateTime.from_iso8601(timestamp)
      refute Map.has_key?(entry, "user_agent")
    end

    test "a scope without an account has no tenant", %{user: user} do
      enable()

      :ok = Audit.log(Accounts.Scope.for_user(user), "user.logged_in", {"user", user.id})

      assert [entry] = entries()
      assert entry["actor_id"] == user.id
      refute Map.has_key?(entry, "external_tenant_id")
    end

    test "is dropped when the caller's transaction rolls back", %{scope: scope} do
      enable()

      Repo.transaction(fn ->
        :ok = Audit.log(scope, "thing.done", {"thing", 1})
        Repo.rollback(:nope)
      end)

      assert entries() == []
    end
  end

  describe "DeliverJob.run/1" do
    test "posts the entry with the API key and returns GoodAudit's id" do
      test_pid = self()

      enable(fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request, conn.method, conn.request_path, conn.req_headers, body})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(201, ~s({"data": {"id": "ga_1"}}))
      end)

      entry = %{"actor_id" => "u", "action" => "a", "resource_type" => "t", "resource_id" => "1"}

      assert DeliverJob.run(%{"entry" => entry}) == %{"id" => "ga_1"}

      assert_received {:request, "POST", "/api/v1/audit-logs", headers, body}
      assert {"authorization", "Bearer sk_test"} in headers
      assert Jason.decode!(body) == entry
    end

    test "raises on a rejected entry so PgFlow retries" do
      enable(fn conn -> Plug.Conn.send_resp(conn, 422, ~s({"errors": {}})) end)

      assert_raise RuntimeError, ~r/HTTP 422/, fn ->
        DeliverJob.run(%{"entry" => %{"action" => "a"}})
      end
    end
  end

  describe "upstream writes" do
    test "only actual membership lock transitions are recorded", ctx do
      enable()
      %{id: id, user_id: user_id} = account_user_fixture(user_fixture(), ctx.account, :member)

      assert {:ok, %{locked_at: %DateTime{} = at}} = Accounts.lock_account_member(ctx.scope, id)
      assert {:ok, %{locked_at: ^at}} = Accounts.lock_account_member(ctx.scope, id)
      assert {:ok, %{locked_at: nil}} = Accounts.unlock_account_member(ctx.scope, id)
      assert {:ok, %{locked_at: nil}} = Accounts.unlock_account_member(ctx.scope, id)

      assert [%{"resource_id" => ^id, "metadata" => %{"user_id" => ^user_id}}] =
               entries("member.locked")

      assert [%{"resource_id" => ^id, "metadata" => %{"user_id" => ^user_id}}] =
               entries("member.unlocked")
    end

    test "inviting, re-roling and removing a member are recorded", ctx do
      enable()
      member = role_fixture(ctx.account)

      {:ok, account_user} = Accounts.invite_user_to_account(ctx.scope, "new@example.com", [])
      {:ok, _} = Authorization.set_member_roles(ctx.scope, account_user.id, [member.id])
      :ok = Accounts.delete_account_member(ctx.scope, account_user.id)

      assert [%{"resource_id" => id, "metadata" => %{"user_id" => user_id}}] =
               entries("member.invited")

      assert id == account_user.id
      assert user_id == account_user.user_id

      assert [%{"metadata" => %{"added_role_ids" => [role_id], "removed_role_ids" => []}}] =
               entries("member.roles_changed")

      assert role_id == member.id
      assert [%{"resource_id" => ^id}] = entries("member.removed")
    end

    test "a refused write records nothing", ctx do
      enable()
      outsider = user_fixture()
      account_user_fixture(outsider, ctx.account, :member)
      scope = account_scope_fixture(outsider, ctx.account)

      assert {:error, :unauthorized} =
               Accounts.invite_user_to_account(scope, "new@example.com", [])

      assert entries() == []
    end

    test "role changes record the role's permissions", %{scope: scope} do
      enable()

      {:ok, role} =
        Authorization.create_role(scope, %{name: "Ops", permissions: ["members:invite"]})

      {:ok, _} = Authorization.delete_role(scope, role.id)

      assert [%{"metadata" => %{"name" => "Ops", "permissions" => ["members:invite"]}}] =
               entries("role.created")

      assert [%{"resource_id" => id}] = entries("role.deleted")
      assert id == role.id
    end
  end

  describe "impersonation" do
    alias GoodBase.Accounts.{Impersonation, Scope}

    defp session_token_id(user),
      do: Accounts.session_token_id(Accounts.generate_user_session_token(user))

    test "records start and end as the impersonator, and writes made meanwhile", ctx do
      enable()
      admin = user_fixture()
      account_user_fixture(admin, ctx.account, :admin)
      token_id = session_token_id(ctx.user)

      {:ok, row} = Impersonation.start(ctx.scope, admin.id, session_token_id: token_id)
      {:ok, impersonator, target} = Impersonation.check(row, ctx.user)

      {:ok, scope} =
        Scope.for_user(ctx.user)
        |> Scope.impersonate(target.user, impersonator)
        |> Authorization.load_scope(ctx.account)

      {:ok, _role} =
        Authorization.create_role(scope, %{name: "Viewers", permissions: ["members:view"]})

      {:ok, [_]} = Impersonation.stop(ctx.user, token_id, :stopped)

      assert [started] = entries("impersonation.started")
      assert started["actor_id"] == ctx.user.id
      assert started["external_tenant_id"] == ctx.account.id
      assert {started["resource_type"], started["resource_id"]} == {"user", admin.id}
      assert %{"impersonation_id" => id, "kind" => "account"} = started["metadata"]
      assert id == row.id

      # Made as the admin, by the owner at the keyboard.
      assert [created] = entries("role.created")
      assert created["actor_id"] == ctx.user.id

      assert created["metadata"]["impersonation"] == %{
               "id" => row.id,
               "kind" => "account",
               "target_user_id" => admin.id
             }

      assert [ended] = entries("impersonation.ended")
      assert ended["actor_id"] == ctx.user.id
      assert ended["metadata"]["reason"] == "stopped"
    end

    test "an installation impersonation has no tenant, and records its expiry", ctx do
      enable()
      operator = superadmin_fixture()

      {:ok, row} =
        Impersonation.start(Scope.for_user(operator), ctx.user.id,
          session_token_id: session_token_id(operator)
        )

      past = DateTime.add(DateTime.utc_now(), -1, :second)

      row =
        row
        |> Ecto.Changeset.change(started_at: DateTime.add(past, -60, :minute), expires_at: past)
        |> Repo.update!()

      assert {:error, :expired} = Impersonation.check(row, operator)

      assert [started] = entries("impersonation.started")
      assert started["actor_id"] == operator.id
      refute Map.has_key?(started, "external_tenant_id")
      assert started["metadata"]["kind"] == "installation"

      assert [ended] = entries("impersonation.ended")
      assert ended["metadata"]["reason"] == "expired"
    end
  end
end
