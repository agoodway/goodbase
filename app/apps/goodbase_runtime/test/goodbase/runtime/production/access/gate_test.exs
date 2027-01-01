defmodule GoodBase.Runtime.Production.Access.GateTest do
  use ExUnit.Case, async: false

  import GoodBase.AccountsFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, Oauth, Repo, TestEnv}
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Runtime.Production.Access.{Collection, Gate, Page}
  alias GoodBase.Runtime.Production.Policy
  alias GoodBase.Runtime.Production.Reads.Principal
  alias GoodBase.Runtime.Production.Storage.Approval
  alias GoodBase.Runtime.ProductionReader
  alias GoodBaseWeb.Plugs.ApiAuth
  alias Plug.Conn

  setup_all do
    {scenario, []} =
      Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)

    %{scenario: scenario}
  end

  setup %{scenario: scenario} do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    n = System.unique_integer([:positive])
    {:ok, user} = Accounts.register_user(%{email: "runtime#{n}@example.com"})
    user = user |> User.confirm_changeset() |> Repo.update!()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Runtime #{n}"}, user_fixture())

    request = %{
      deployment: scenario.policy[:deployment],
      reason: :investigation,
      operation: :nodes,
      runtime_id: nil
    }

    context = %{
      account: account,
      user: user,
      request: request,
      scenario: scenario
    }

    reader_context(context)
  end

  defp reader_context(c, opts \\ []) do
    access = ProductionReader.reader(c.user, c.account, opts)
    ProductionReader.approve(access, c.account, c.scenario.origin)
    c |> Map.merge(%{access: access, conn: access.conn}) |> allow()
  end

  defp allow(c) do
    account = List.last(c.scenario.policy[:accounts])
    account = %{account | id: c.account.id}
    {:ok, policy} = Policy.parse(Keyword.put(c.scenario.policy, :accounts, [account]))
    now = c.scenario.now

    sources = %{
      pin: fn -> Policy.pin(policy) end,
      now: fn -> now end,
      ledger: fn event, grant ->
        send(self(), {:audit, event, grant})
        :ok
      end
    }

    Map.merge(c, %{policy: policy, sources: sources})
  end

  defp read(c, work \\ fn _ -> {:ok, :complete, :evidence} end),
    do: Gate.read(c.policy, c.conn, c.request, c.sources, work)

  defp denied(c) do
    assert {:error, :forbidden} = read(c, fn _ -> send(self(), :dispatched) end)
    refute_received :dispatched
  end

  test "an approved superadmin login reads an account it does not belong to", c do
    refute Accounts.get_account_user(c.user, c.account)

    for operation <- [
          :nodes,
          :observations,
          :observation,
          :incidents,
          :incident,
          :operation_examples
        ] do
      boot = if operation in [:observations, :observation], do: c.scenario.trigger.runtime_id
      request = %{c.request | operation: operation, runtime_id: boot}

      expected =
        Map.merge(request, %{
          account_id: c.account.id,
          user_id: c.user.id,
          grant_id: c.access.grant.id,
          grant_generation: 1,
          token_expires_at: DateTime.from_unix!(c.access.row.expires_at)
        })

      assert {:ok, :partial, :evidence} =
               read(%{c | request: request}, fn grant ->
                 assert_received {:audit, :attempt, nil}
                 send(self(), {:dispatched, grant})
                 {:ok, :partial, :evidence}
               end)

      assert_received {:dispatched, %{binding: ^expected, actor: :agent} = grant}
      assert_received {:audit, :partial, ^grant}
      refute inspect(grant, limit: :infinity) =~ c.access.token
    end
  end

  test "unapproved logins, other scopes and swapped tokens cannot dispatch", c do
    other = reader_context(c)
    unapprove(other)
    denied(other)

    for scopes <- [["api:write"], ["api:read", "api:write"]],
        do: denied(reader_context(c, scopes: scopes))

    denied(%{c | conn: Conn.delete_req_header(c.conn, "authorization")})

    for header <- ["Bearer " <> other.access.token, "Basic " <> c.access.token, "Bearer "],
        do: denied(%{c | conn: Conn.put_req_header(c.conn, "authorization", header)})

    for resource <- [Oauth.account_mcp_url(c.account.slug), Oauth.admin_mcp_url()] do
      token = oauth_access_token_fixture(c.user, resource: resource)
      denied(%{c | conn: Conn.put_req_header(c.conn, "authorization", "Bearer " <> token)})
    end
  end

  test "the account header must name the selected account exactly once", c do
    denied(%{c | conn: Conn.delete_req_header(c.conn, "x-goodbase-account")})

    for slug <- ["", "other", String.upcase(c.account.slug)],
        do: denied(%{c | conn: Conn.put_req_header(c.conn, "x-goodbase-account", slug)})

    twice = [{"x-goodbase-account", c.account.slug} | c.conn.req_headers]
    denied(%{c | conn: %{c.conn | req_headers: twice}})
  end

  test "an approval opens only the account it names", c do
    {:ok, other} = Accounts.create_account_with_owner(%{name: "Second"}, c.user)
    template = List.last(c.scenario.policy[:accounts])
    accounts = for %{id: id} <- [c.account, other], do: %{template | id: id}
    {:ok, policy} = Policy.parse(Keyword.put(c.scenario.policy, :accounts, accounts))
    first = %{c | policy: policy, sources: %{c.sources | pin: fn -> Policy.pin(policy) end}}
    second = %{first | conn: ProductionReader.connect(c.access.token, other)}
    denied(second)

    ProductionReader.approve(c.access, other, c.scenario.origin, 15)

    for {reader, account} <- [{first, c.account}, {second, other}] do
      assert {:ok, :complete, grant} = read(reader, &{:ok, :complete, &1})
      assert grant.binding.account_id == account.id
      assert grant.binding.grant_id == c.access.grant.id
    end

    later = fn c -> put_in(c.sources.now, fn -> DateTime.add(c.scenario.origin, 15) end) end
    assert {:ok, :complete, :evidence} = read(later.(first))
    denied(later.(second))
  end

  test "re-authorizing yields a login that stays denied until it is approved", c do
    again = reader_context(c, client: c.access.client)
    unapprove(again)
    refute again.access.grant.id == c.access.grant.id
    denied(again)
    ProductionReader.approve(again.access, c.account, c.scenario.origin)
    assert {:ok, :complete, :evidence} = read(again)
  end

  test "rejects service accounts, admin keys, sessions and conflicting identities", c do
    {_, admin} = admin_api_key_fixture(Repo.get!(User, c.user.id), cross_account: true)
    service = service_account_api_key_fixture(c.account, permissions: ["files:view"])
    service_oauth = service_account_access_token_fixture(c.account, permissions: ["files:view"])

    for token <- [admin, service, service_oauth] do
      header = "Bearer " <> token
      presented = Conn.put_req_header(Plug.Test.conn(:get, "/"), "authorization", header)
      authenticated = ApiAuth.call(presented, :require_api_auth)
      refute authenticated.halted

      denied(%{
        c
        | conn: Conn.put_req_header(authenticated, "x-goodbase-account", c.account.slug)
      })

      denied(%{c | conn: Conn.put_req_header(c.conn, "authorization", header)})
    end

    denied(%{c | conn: Conn.halt(c.conn)})
    denied(%{c | conn: hd(c.scenario.principals)})

    session =
      Plug.Test.conn(:get, "/")
      |> Conn.put_req_header("x-goodbase-account", c.account.slug)
      |> Conn.assign(:current_scope, c.conn.assigns.current_scope)

    denied(%{c | conn: session})

    for {field, value} <- [
          current_oauth_token: nil,
          current_oauth_token: %{scopes: ["api:read"]},
          current_service_credential: %{},
          current_admin_api_key: %{},
          current_user: %{c.user | id: Ecto.UUID.generate()},
          current_account: %{c.account | id: Ecto.UUID.generate()},
          current_account_user: %{}
        ] do
      denied(%{c | conn: Conn.assign(c.conn, field, value)})
    end

    scope = c.conn.assigns.current_scope

    for attrs <- [
          %{impersonator: %{}},
          %{service_account: %{}},
          %{service_credential: %{}},
          %{execution: %{}},
          %{admin_api_key: %{cross_account: true}},
          %{account: c.account},
          %{account_user: %{}},
          %{user: %{c.user | id: Ecto.UUID.generate()}}
        ] do
      denied(%{c | conn: Conn.assign(c.conn, :current_scope, Map.merge(scope, attrs))})
    end
  end

  test "examples may only be read to investigate", c do
    examples = put_in(c.request.operation, :operation_examples)
    assert {:ok, :complete, :evidence} = read(examples)
    for reason <- [:incident, :verification], do: denied(put_in(examples.request.reason, reason))
  end

  test "the account's owner cannot read, even with an approval row and a superadmin's scope", c do
    owner = user_fixture()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Owned"}, owner)
    other = reader_context(%{c | user: owner, account: account})
    assert {:ok, :complete, :evidence} = read(other)
    {:ok, _} = Accounts.set_superadmin(Repo.get!(User, owner.id), false)
    denied(other)
    denied(%{other | conn: Conn.assign(other.conn, :current_scope, c.conn.assigns.current_scope)})
    forged = %{other.conn.assigns.current_scope | user: %{owner | superadmin: true}}
    denied(%{other | conn: Conn.assign(other.conn, :current_scope, forged)})
  end

  describe "a superadmin on a page" do
    setup c do
      scope = Scope.for_user(Repo.get!(User, c.user.id))
      page = %{Page.open(scope, c.account.id) | opened_at: c.scenario.origin}
      unapprove(c)
      Map.merge(c, %{scope: scope, conn: page, request: %{c.request | operation: :incident}})
    end

    test "reads retained evidence of any recorded account without an approval", c do
      for operation <- [:incidents, :incident, :operation_examples] do
        assert {:ok, :complete, grant} =
                 read(put_in(c.request.operation, operation), &{:ok, :complete, &1})

        assert %{actor: :human, binding: binding} = grant
        assert binding.account_id == c.account.id
        assert binding.user_id == c.user.id
        assert is_nil(binding.grant_id)
        assert :error = Principal.resolve(binding)
      end

      denied(put_in(c.request.operation, :nodes))
      live = %{operation: :observations, runtime_id: c.scenario.trigger.runtime_id}
      denied(%{c | request: Map.merge(c.request, live)})
    end

    test "lasts one minute", c do
      at = &put_in(c.sources.now, fn -> DateTime.add(c.scenario.origin, &1) end)
      assert {:ok, :complete, :evidence} = read(at.(59))
      denied(at.(60))
    end

    test "refuses everyone else and accounts that are not recorded", c do
      ordinary = Scope.for_user(user_fixture())
      denied(put_in(c.conn.scope, ordinary))
      denied(put_in(c.conn.scope, %{ordinary | user: %{ordinary.user | superadmin: true}}))
      denied(put_in(c.conn.scope, %{c.scope | impersonator: ordinary.user}))
      denied(put_in(c.conn.scope, %{c.scope | admin_api_key: %{cross_account: true}}))
      {:ok, other} = Accounts.create_account_with_owner(%{name: "Unrecorded"}, c.user)
      denied(put_in(c.conn.account_id, other.id))
    end

    test "ends when its user stops being a superadmin during the read", c do
      assert {:error, :forbidden} =
               read(c, fn _ ->
                 {:ok, _} = Accounts.set_superadmin(Repo.get!(User, c.user.id), false)
                 {:ok, :complete, :secret}
               end)

      assert_received {:audit, :forbidden, %{actor: :human}}
    end
  end

  test "an approval that expires during dispatch blocks delivery", c do
    now = c.scenario.now
    sources = %{c.sources | now: fn -> Process.get(:now, now) end}

    assert {:error, :forbidden} =
             read(%{c | sources: sources}, fn grant ->
               Process.put(:now, grant.expires_at)
               {:ok, :complete, :secret}
             end)

    assert_received {:audit, :forbidden, %{actor: :agent}}
  end

  test "a revoked grant blocks release and redispatch independently of automatic capture", c do
    assert {:error, :forbidden} =
             read(c, fn _ ->
               :ok = ProductionReader.revoke(c.access)
               {:ok, :complete, :secret}
             end)

    assert_received {:audit, :forbidden, %{actor: :agent}}
    denied(c)
    trigger = %{c.scenario.trigger | account_id: c.account.id}
    sources = Map.put(c.sources, :ledger_ready, fn -> :ok end)

    assert {:ok, %{actor: :system, binding: ^trigger}} =
             Collection.capture(c.policy, trigger, sources)

    Repo.update!(Ecto.Changeset.change(c.account, status: :suspended))
    assert {:error, :forbidden} = Collection.capture(c.policy, trigger, sources)
  end

  for {subject, attrs} <- [
        demoted_user: [superadmin: false],
        user: [confirmed_at: nil],
        account: [status: :suspended]
      ] do
    test "fresh #{subject} check suppresses in-flight data", c do
      assert {:error, :forbidden} =
               read(c, fn _ ->
                 c[unquote(if subject == :account, do: :account, else: :user)]
                 |> Repo.reload!()
                 |> Ecto.Changeset.change(unquote(Macro.escape(attrs)))
                 |> Repo.update!()

                 {:ok, :complete, :secret}
               end)
    end
  end

  test "a new generation, other scopes, a revoked or expired token suppress in-flight data", c do
    changes = [
      fn access -> ProductionReader.advance(access) end,
      fn %{grant: grant} -> update(grant, scopes: ["api:read", "api:write"]) end,
      fn %{grant: grant} -> update(grant, revoked_at: DateTime.utc_now()) end,
      fn %{row: row} -> update(row, expires_at: System.system_time(:second) - 1) end,
      fn %{row: row} -> update(row, revoked_at: DateTime.utc_now()) end
    ]

    for change <- changes do
      fresh = reader_context(c)

      assert {:error, :forbidden} =
               read(fresh, fn _ ->
                 change.(fresh.access)
                 {:ok, :complete, :secret}
               end)

      denied(fresh)
    end
  end

  test "revoking the approval suppresses in-flight data and later reads", c do
    assert {:error, :forbidden} =
             read(c, fn _ ->
               unapprove(c)
               {:ok, :complete, :secret}
             end)

    denied(c)
  end

  test "turning the OAuth server off ends production reads", c do
    config = Application.get_env(:goodbase, Oauth)
    TestEnv.put_env_on_exit(:goodbase, Oauth, Keyword.put(config, :enabled, false))
    denied(c)
  end

  test "the access token's own expiry ends the read before the approval", c do
    now = DateTime.utc_now(:second)
    access = ProductionReader.reader(c.user, c.account, expires_in: 60)
    ProductionReader.approve(access, c.account, now)
    c = %{c | conn: access.conn}
    expiry = DateTime.from_unix!(access.row.expires_at)
    c = put_in(c.sources.now, fn -> now end)

    assert {:ok, :complete, ^expiry} = read(c, &{:ok, :complete, &1.expires_at})
    denied(put_in(c.sources.now, fn -> expiry end))
  end

  test "a boot refreshes the binding from live rows without the token", c do
    assert {:ok, :complete, binding} = read(c, &{:ok, :complete, &1.binding})
    assert {:ok, principal} = Principal.resolve(binding)
    assert principal.expires_at == binding.token_expires_at
    assert principal.grant_id == c.access.grant.id
    assert principal.user_id == c.user.id
    stranger = user_fixture()
    {:ok, _} = Accounts.set_superadmin(stranger, true)
    foreign = ProductionReader.reader(c.user, c.account).grant

    for changed <- [
          %{grant_id: Ecto.UUID.generate()},
          %{grant_generation: 2},
          %{account_id: Ecto.UUID.generate()},
          %{user_id: stranger.id},
          %{token_expires_at: nil}
        ],
        do: assert(:error = Principal.resolve(Map.merge(binding, changed)))

    update(foreign, user_id: stranger.id)
    assert :error = Principal.resolve(%{binding | grant_id: foreign.id})

    changes = [
      fn c -> ProductionReader.revoke(c.access) end,
      fn c -> ProductionReader.advance(c.access) end,
      fn c -> update(c.access.grant, scopes: ["api:read", "api:write"]) end,
      fn c -> update(c.access.row, expires_at: 0) end,
      fn c -> {:ok, _} = Accounts.set_superadmin(Repo.get!(User, c.user.id), false) end,
      fn c -> update(c.user, confirmed_at: nil) end,
      fn c -> update(c.account, status: :suspended) end,
      fn c -> unapprove(c) end
    ]

    for change <- changes do
      Repo.transaction(fn ->
        change.(c)
        assert :error = Principal.resolve(binding)
        Repo.rollback(:restore)
      end)
    end

    assert {:ok, ^principal} = Principal.resolve(binding)
  end

  test "an unreachable database is an outage, never a denial", c do
    assert {:ok, :complete, binding} = read(c, &{:ok, :complete, &1.binding})

    Repo.transaction(fn ->
      Repo.query!("SET LOCAL search_path TO pg_catalog")
      assert {:error, :store_unavailable} = Principal.resolve(binding)
      Repo.rollback(:restore)
    end)

    Repo.transaction(fn ->
      Repo.query!("SET LOCAL search_path TO pg_catalog")
      assert {:error, :store_unavailable} = read(c, fn _ -> send(self(), :dispatched) end)
      Repo.rollback(:restore)
    end)

    refute_received :dispatched
    assert {:ok, :complete, :evidence} = read(c)
  end

  defp update(struct, attrs), do: Repo.update!(Ecto.Changeset.change(struct, attrs))

  defp unapprove(%{access: %{grant: grant}, account: account}),
    do: Repo.delete!(Repo.get_by!(Approval, grant_id: grant.id, account_id: account.id))

  test "pin loss, expiry and operator mismatch fail closed", c do
    denied(put_in(c.request.deployment, "other"))
    denied(put_in(c.request.operation, :trace))
    denied(put_in(c.sources.now, fn -> ~U[2026-12-13 16:00:00Z] end))

    assert {:error, :invalid_request} =
             read(%{c | request: Map.put(c.request, :account_id, c.account.id)})

    for pin <- [
          nil,
          %{Policy.pin(c.policy) | enabled: false},
          %{Policy.pin(c.policy) | generation: 8}
        ] do
      sources = %{c.sources | pin: fn -> Process.get(:pin, Policy.pin(c.policy)) end}

      assert {:error, :policy_unavailable} =
               read(%{c | sources: sources}, fn _ ->
                 Process.put(:pin, pin)
                 {:ok, :partial, :secret}
               end)

      Process.delete(:pin)
    end
  end

  test "ledger failures prevent admission and delivery, without upgrading denials", c do
    failed = put_in(c.sources.ledger, fn _, _ -> exit(:offline) end)
    assert {:error, :audit_unavailable} = read(failed, fn _ -> send(self(), :dispatched) end)
    refute_received :dispatched

    terminal =
      put_in(c.sources.ledger, fn
        :attempt, nil -> :ok
        _, _ -> {:error, :offline}
      end)

    assert {:error, :audit_unavailable} = read(terminal)
    assert {:error, :not_found} = read(terminal, fn _ -> {:error, :not_found} end)
    denied(put_in(terminal.request.reason, :invalid))
    assert {:error, :interrupted} = read(c, fn _ -> raise "private" end)
    assert_received {:audit, :interrupted, %{actor: :agent}}
  end

  test "a revocation during the terminal commit still vetoes release", c do
    sources = %{
      c.sources
      | ledger: fn
          :attempt, nil ->
            :ok

          :complete, _ ->
            :ok = ProductionReader.revoke(c.access)
            :ok
        end
    }

    assert {:error, :forbidden} = read(%{c | sources: sources})
  end
end
