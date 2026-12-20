defmodule GoodBase.Runtime.Production.Access.GateTest do
  use ExUnit.Case, async: false

  import GoodBase.AccountsFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, Authorization, Oauth, Repo, TestEnv}
  alias GoodBase.Accounts.User
  alias GoodBase.Authorization.Catalog
  alias GoodBase.Runtime.Production.Access.{Collection, Gate, Permissions}
  alias GoodBase.Runtime.Production.Policy
  alias GoodBase.Runtime.Production.Reads.Principal
  alias GoodBase.Runtime.ProductionReader
  alias GoodBaseWeb.Plugs.ApiAuth
  alias Plug.Conn

  setup_all do
    {scenario, []} =
      Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)

    previous = Application.fetch_env(:goodbase, :extra_permission_features)
    features = Application.get_env(:goodbase, :extra_permission_features, [])

    Application.put_env(
      :goodbase,
      :extra_permission_features,
      Keyword.put(features, :runtime, Permissions)
    )

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:goodbase, :extra_permission_features, value)
        :error -> Application.delete_env(:goodbase, :extra_permission_features)
      end
    end)

    %{scenario: scenario}
  end

  setup %{scenario: scenario} do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    n = System.unique_integer([:positive])
    {:ok, user} = Accounts.register_user(%{email: "runtime#{n}@example.com"})
    user = user |> User.confirm_changeset() |> Repo.update!()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Runtime #{n}"}, user)
    member = Accounts.get_account_user(user, account)

    request = %{
      deployment: scenario.policy[:deployment],
      reason: :investigation,
      operation: :nodes,
      runtime_id: nil
    }

    context = %{
      account: account,
      member: member,
      user: user,
      request: request,
      scenario: scenario
    }

    reader_context(context)
  end

  defp reader_context(c, opts \\ []) do
    access = ProductionReader.reader(c.user, c.account, opts)
    c |> Map.merge(%{access: access, conn: access.conn}) |> allow()
  end

  defp allow(c, rights \\ [:history, :incidents]) do
    account = List.last(c.scenario.policy[:accounts])
    reader = %{hd(account.readers) | grant_id: c.access.grant.id, rights: rights}
    account = %{account | id: c.account.id, readers: [reader]}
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

  test "real ApiAuth token yields only the configured identity and grant for the five reads", c do
    assert :ok = Catalog.validate!()
    assert Permissions.key() == "runtime"
    assert Enum.all?(Permissions.permissions(), &(&1.default_roles == []))

    for operation <- [:nodes, :observations, :observation, :incidents, :incident] do
      boot = if operation in [:observations, :observation], do: c.scenario.trigger.runtime_id
      request = %{c.request | operation: operation, runtime_id: boot}

      expected =
        Map.merge(request, %{
          account_id: c.account.id,
          member_id: c.member.id,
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

  test "unlisted grants, other scopes and swapped tokens cannot dispatch", c do
    unlisted = reader_context(c)
    denied(%{c | conn: unlisted.conn})

    for scopes <- [["api:write"], ["api:read", "api:write"]],
        do: denied(reader_context(c, scopes: scopes))

    denied(%{c | conn: Conn.delete_req_header(c.conn, "authorization")})

    for header <- ["Bearer " <> unlisted.access.token, "Basic " <> c.access.token, "Bearer "],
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

  test "a listed grant reads only the account it is listed under", c do
    {:ok, other} = Accounts.create_account_with_owner(%{name: "Second"}, c.user)
    denied(%{c | conn: ProductionReader.connect(c.access.token, c.user, other)})
    assert {:ok, :complete, :evidence} = read(c)
  end

  test "one grant listed under two accounts gets only the selected listing", c do
    {:ok, other} = Accounts.create_account_with_owner(%{name: "Second"}, c.user)
    template = List.last(c.scenario.policy[:accounts])
    reader = %{hd(template.readers) | grant_id: c.access.grant.id}
    soon = DateTime.add(c.scenario.now, 5)

    listings = [
      %{template | id: c.account.id, readers: [%{reader | rights: [:history, :incidents]}]},
      %{template | id: other.id, readers: [%{reader | rights: [:history], until: soon}]}
    ]

    {:ok, policy} = Policy.parse(Keyword.put(c.scenario.policy, :accounts, listings))
    first = %{c | policy: policy, sources: %{c.sources | pin: fn -> Policy.pin(policy) end}}
    second = %{first | conn: ProductionReader.connect(c.access.token, c.user, other)}

    for {reader, account} <- [{first, c.account}, {second, other}] do
      assert {:ok, :complete, grant} = read(reader, &{:ok, :complete, &1})
      assert grant.binding.account_id == account.id
      assert grant.binding.grant_id == c.access.grant.id
    end

    incidents = &%{&1 | request: %{c.request | operation: :incidents}}
    assert {:ok, :complete, :evidence} = read(incidents.(first))
    denied(incidents.(second))

    later = fn c -> put_in(c.sources.now, fn -> soon end) end
    assert {:ok, :complete, :evidence} = read(later.(first))
    denied(later.(second))
  end

  test "re-authorizing yields a grant that stays denied until it is listed", c do
    again = reader_context(c, client: c.access.client)
    refute again.access.grant.id == c.access.grant.id
    denied(%{c | conn: again.conn})
    assert {:ok, :complete, :evidence} = read(again)
  end

  test "rejects service accounts, admin keys, sessions and conflicting identities", c do
    {:ok, _} = Accounts.set_superadmin(c.user, true)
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
          current_account_user: %{c.member | id: Ecto.UUID.generate()}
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
          %{account_user: nil},
          %{user: %{c.user | id: Ecto.UUID.generate()}}
        ] do
      denied(%{c | conn: Conn.assign(c.conn, :current_scope, Map.merge(scope, attrs))})
    end
  end

  @tag capture_log: true
  test "even a superadmin owner needs both operator rights and fresh account permissions", c do
    {:ok, _} = Accounts.set_superadmin(c.user, true)
    incident = put_in(c.request.operation, :incident)
    denied(allow(incident, [:history]))

    {:ok, _} =
      Authorization.set_account_permissions(c.account, :custom, [
        "runtime:inspect"
      ])

    assert {:ok, :complete, :evidence} = read(c)
    denied(incident)

    {:ok, _} =
      Authorization.set_account_permissions(c.account, :custom, ["runtime:incidents"])

    denied(c)
    denied(incident)
  end

  test "a member cannot borrow the owner scope or its loaded permissions", c do
    {:ok, user} =
      Accounts.register_user(%{email: "member#{System.unique_integer([:positive])}@example.com"})

    user = user |> User.confirm_changeset() |> Repo.update!()
    {:ok, member} = Accounts.create_account_user(%{account_id: c.account.id, user_id: user.id})

    :ok =
      Authorization.assign_initial_roles(member, [
        Authorization.template_role(c.account.id, "member")
      ])

    other = reader_context(%{c | user: user, member: member})
    denied(other)
    denied(%{other | conn: Conn.assign(other.conn, :current_scope, c.conn.assigns.current_scope)})
    forged = %{other.conn.assigns.current_scope | owner?: true, permissions: Catalog.names()}
    denied(%{other | conn: Conn.assign(other.conn, :current_scope, forged)})
  end

  @tag capture_log: true
  test "incident permission loss between dispatch and delivery suppresses the result", c do
    assert {:error, :forbidden} =
             read(put_in(c.request.operation, :incident), fn _ ->
               {:ok, _} =
                 Authorization.set_account_permissions(c.account, :custom, [
                   "runtime:inspect"
                 ])

               {:ok, :complete, :secret}
             end)

    assert_received {:audit, :forbidden, %{actor: :agent}}
    assert {:ok, :complete, :evidence} = read(c)
  end

  test "agent grant expiry during dispatch blocks delivery", c do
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
        member: [locked_at: DateTime.utc_now()],
        user: [confirmed_at: nil],
        account: [status: :suspended]
      ] do
    test "fresh #{subject} check suppresses in-flight data", c do
      assert {:error, :forbidden} =
               read(c, fn _ ->
                 c[unquote(subject)]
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

  test "a removed member loses access at once", c do
    Repo.delete!(c.member)
    denied(c)
  end

  test "turning the OAuth server off ends production reads", c do
    config = Application.get_env(:goodbase, Oauth)
    TestEnv.put_env_on_exit(:goodbase, Oauth, Keyword.put(config, :enabled, false))
    denied(c)
  end

  test "the access token's own expiry ends the grant before the operator window", c do
    now = DateTime.utc_now(:second)
    access = ProductionReader.reader(c.user, c.account, expires_in: 60)
    c = allow(%{c | access: access, conn: access.conn})
    expiry = DateTime.from_unix!(access.row.expires_at)
    [reader] = List.last(c.scenario.policy[:accounts]).readers

    reader = %{
      reader
      | grant_id: access.grant.id,
        issued_at: now,
        until: DateTime.add(now, 3600)
    }

    account = %{id: c.account.id, readers: [reader], rules: []}
    {:ok, policy} = Policy.parse(Keyword.put(c.scenario.policy, :accounts, [account]))
    sources = %{c.sources | pin: fn -> Policy.pin(policy) end, now: fn -> now end}
    c = %{c | policy: policy, sources: sources}

    assert {:ok, :complete, ^expiry} = read(c, &{:ok, :complete, &1.expires_at})
    denied(put_in(c.sources.now, fn -> expiry end))
  end

  test "a boot refreshes the binding from live rows without the token", c do
    assert {:ok, :complete, binding} = read(c, &{:ok, :complete, &1.binding})
    assert {:ok, principal} = Principal.resolve(binding)
    assert principal.expires_at == binding.token_expires_at
    assert principal.grant_id == c.access.grant.id
    assert principal.inspect and principal.incidents
    stranger = user_fixture()
    foreign = ProductionReader.reader(c.user, c.account).grant

    for changed <- [
          %{grant_id: Ecto.UUID.generate()},
          %{grant_generation: 2},
          %{account_id: Ecto.UUID.generate()},
          %{member_id: Ecto.UUID.generate()},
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
      fn c -> update(c.member, locked_at: DateTime.utc_now()) end,
      fn c -> update(c.user, confirmed_at: nil) end,
      fn c -> update(c.account, status: :suspended) end,
      fn c -> Repo.delete!(c.member) end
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
