defmodule GoodBase.ServiceAccountsTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}
  alias GoodBase.{Accounts, Audit, Authorization, Repo, ServiceAccounts, TestEnv}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Accounts.ServiceAccount.Event
  alias GoodBase.Authorization.ExecutionEvent
  alias GoodBase.Oauth.Grants

  defmodule Resolver do
    @behaviour GoodBase.Authorization.Execution
    @impl true
    def resolve_execution(ref), do: Process.get({__MODULE__, ref}, {:error, :unauthorized})
    @impl true
    def authorize_resource(_, _, resource, %{resource: expected}) when resource == expected,
      do: :ok

    def authorize_resource(_, _, _, _), do: {:error, :unauthorized}
  end

  defmodule Loader do
    def load_scope(scope, :service_account),
      do: %{scope | user: :forged, owner?: true, assigns: %{loaded: true}}
  end

  defmodule EvidenceSink do
    @behaviour GoodBase.Audit.Sink
    def enabled?, do: true
    def mode, do: :sync

    def deliver(_) do
      case Process.get(:hold) do
        nil ->
          {:error, :offline}

        parent ->
          send(parent, {:locked, self()})

          receive do
            :commit -> :ok
          after
            5000 -> {:error, :timeout}
          end
      end
    end
  end

  setup tags do
    :ok = Sandbox.checkout(Repo, sandbox: !tags[:committed])

    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts,
      safe_permissions: ["files:view"],
      resolvers: [test: Resolver]
    )

    %{account: account, user: user} = member_with_template_role("owner")

    if tags[:committed] do
      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.delete!(account)
          Repo.delete!(user)
        end)
      end)
    end

    owner = account_scope_fixture(user, account)
    {:ok, bot} = ServiceAccounts.create(owner, %{name: " Index ", purpose: "secret-sentinel"})
    %{owner: owner, bot: bot}
  end

  defp opts(s), do: [lock_version: s.lock_version, reason: "review"]

  test "a blank name or purpose is a changeset error", %{owner: owner, bot: bot} do
    for field <- [:name, :purpose], blank <- ["", " ", " \n\t", nil] do
      attrs = Map.put(%{name: "Other", purpose: "Reports"}, field, blank)

      assert {:error, %Ecto.Changeset{errors: [{^field, {"can't be blank", _}}]}} =
               ServiceAccounts.create(owner, attrs)

      assert {:error, %Ecto.Changeset{errors: [{^field, {"can't be blank", _}}]}} =
               ServiceAccounts.update(owner, bot.id, %{field => blank}, opts(bot))
    end

    assert {:ok, %{name: "Index", purpose: "secret-sentinel", lock_version: 1}} =
             ServiceAccounts.fetch(owner, bot.id)
  end

  test "a blank daily cap is refused, not taken as no cap", %{owner: owner, bot: bot} do
    assert {:error, %Ecto.Changeset{errors: [daily_usd_cents: _]}} =
             ServiceAccounts.update(owner, bot.id, %{daily_usd_cents: ""}, opts(bot))
  end

  # One grapheme, seven code points.
  @family "\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}"

  test "text the database cannot store is a changeset error", %{owner: owner, bot: bot} do
    for {field, text} <- [
          name: String.duplicate(@family, 60),
          name: String.duplicate("é", 101),
          name: "a\0b",
          name: "a\xFF",
          purpose: String.duplicate("é", 501),
          purpose: "a\0b"
        ] do
      attrs = Map.put(%{name: "Other", purpose: "Reports"}, field, text)

      assert {:error, %Ecto.Changeset{errors: [{^field, _}]}} =
               ServiceAccounts.create(owner, attrs)

      assert {:error, %Ecto.Changeset{errors: [{^field, _}]}} =
               ServiceAccounts.update(owner, bot.id, %{field => text}, opts(bot))
    end

    longest = %{name: String.duplicate("é", 100), purpose: String.duplicate("é", 500)}
    assert {:ok, _} = ServiceAccounts.create(owner, longest)
  end

  test "a reason holds 200 characters and only storable ones", %{owner: owner, bot: bot} do
    for reason <- [String.duplicate("é", 201), String.duplicate(@family, 60), "a\0b", "a\xFF"] do
      assert {:error, :invalid_options} =
               ServiceAccounts.suspend(owner, bot.id, lock_version: 1, reason: reason)
    end

    reason = String.duplicate("é", 200)

    assert {:ok, %{reason: ^reason}} =
             ServiceAccounts.suspend(owner, bot.id, lock_version: 1, reason: reason)
  end

  test "an id and a cursor may be uppercase", %{owner: owner, bot: bot} do
    %{id: id} = bot
    upper = String.upcase(id)
    assert {:ok, %{id: ^id}} = ServiceAccounts.fetch(owner, upper)
    assert {:ok, %{id: ^id}} = ServiceAccounts.suspend(owner, upper, opts(bot))
    assert {:ok, %{entries: []}} = ServiceAccounts.list(owner, after: upper)

    # Sixteen bytes are also a raw UUID to Ecto, but not an id here.
    raw = Ecto.UUID.dump!(id)
    assert {:error, :not_found} = ServiceAccounts.fetch(owner, raw)
    assert {:error, :invalid_options} = ServiceAccounts.list(owner, after: raw)
  end

  test "validate_permissions!/0 accepts a repeated name and refuses an ineligible one" do
    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts,
      external_permissions: ["files:view", "files:upload", "files:view"]
    )

    assert ServiceAccounts.validate_permissions!() == :ok

    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts,
      external_permissions: ["files:view", "members:view"]
    )

    assert_raise ArgumentError, ~r/\["members:view"\] cannot be offered/, fn ->
      ServiceAccounts.validate_permissions!()
    end
  end

  test "resuming names the permissions that are no longer offered", %{owner: owner, bot: bot} do
    {:ok, stopped} =
      ServiceAccounts.suspend(owner, assign(owner, bot).id, opts(%{bot | lock_version: 2}))

    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts, external_permissions: [])

    assert {:error, {:permissions_not_offered, ["files:view"]}} =
             ServiceAccounts.resume(owner, bot.id, opts(stopped))

    user = user_fixture()
    membership = account_user_fixture(user, owner.account, nil)
    assign_role(membership, role_fixture(owner.account, permissions: ["service_accounts:manage"]))
    manager = account_scope_fixture(user, owner.account)
    assert {:error, :unauthorized} = ServiceAccounts.resume(manager, bot.id, opts(stopped))

    assert {:ok, cleared} = ServiceAccounts.replace_permissions(owner, bot.id, [], opts(stopped))
    assert {:ok, %{status: :active}} = ServiceAccounts.resume(owner, bot.id, opts(cleared))
  end

  defp bind(owner, principal) do
    grant = %{
      account_id: owner.account.id,
      principal: principal,
      user_id: owner.user.id,
      grant_id: "grant",
      generation: 1,
      purpose: "index",
      constraints: %{resource: :file},
      ceiling: ["files:view"]
    }

    Process.put({Resolver, "job"}, {:ok, grant})
    Authorization.load_execution_scope(owner.account.id, principal, {:test, "job"})
  end

  defp assign(owner, bot) do
    {:ok, s} = ServiceAccounts.replace_permissions(owner, bot.id, ["files:view"], opts(bot))
    s
  end

  test "tenant isolation, strict inputs, bounded paging and normalized uniqueness", %{
    owner: owner,
    bot: bot
  } do
    assert bot.name == "Index"
    assert bot.generation == 1
    assert bot.assigned_permissions == []

    assert {:error, %Ecto.Changeset{}} =
             ServiceAccounts.create(owner, %{name: "index", purpose: "duplicate"})

    assert {:error, :invalid_fields} =
             ServiceAccounts.create(owner, %{
               name: "Other",
               purpose: "ok",
               account_id: bot.account_id
             })

    assert {:ok, _} = ServiceAccounts.create(owner, %{name: "Second", purpose: "ok"})
    assert {:ok, %{entries: [a], next_cursor: cursor}} = ServiceAccounts.list(owner, limit: 1)
    assert {:ok, %{entries: [b], next_cursor: nil}} = ServiceAccounts.list(owner, after: cursor)
    refute a.id == b.id
    %{user: u, account: a} = member_with_template_role("owner")
    assert {:error, :not_found} = ServiceAccounts.fetch(account_scope_fixture(u, a), bot.id)

    for name <- ["*", "unknown:x", "roles:manage", "service_accounts:view"] do
      assert {:error, :unauthorized} =
               ServiceAccounts.replace_permissions(owner, bot.id, [name], opts(bot))
    end

    assert {:error, :unauthorized} = ServiceAccounts.fetch(%{owner | impersonator: %{}}, bot.id)
    assert {:error, :unauthorized} = ServiceAccounts.fetch(%{owner | admin_api_key: %{}}, bot.id)
    assert {:error, :invalid_options} = ServiceAccounts.suspend(owner, bot.id, [])
  end

  test "live execution, generation fencing, idempotent stops and tombstones", %{
    owner: owner,
    bot: bot
  } do
    s = assign(owner, bot)
    assert assign(owner, s) == s
    principal = {:service_account, s.id, s.generation}
    assert {:ok, scope} = bind(owner, principal)
    assert Scope.principal(scope) == principal
    assert Scope.real_user(scope) == nil

    assert {:ok, %{account_user: nil, owner?: false}} =
             Authorization.authorize(scope, "files:view", :file)

    assert {:error, :unauthorized} = Authorization.authorize(scope, "files:view", :other)

    assert {:ok, :done} =
             Authorization.permission_transaction(scope, "files:view", :file, fn _ ->
               {:ok, :done}
             end)

    assert [%ExecutionEvent{service_account_id: id, details: %{"permission" => "files:view"}}] =
             Repo.all(from e in ExecutionEvent, where: e.account_id == ^owner.account.id)

    assert id == s.id
    assert {:ok, renamed} = ServiceAccounts.update(owner, s.id, %{name: "Updated"}, opts(s))
    assert renamed.generation == s.generation
    assert {:error, :stale} = ServiceAccounts.suspend(owner, s.id, opts(s))
    assert {:ok, stopped} = ServiceAccounts.suspend(owner, s.id, opts(renamed))
    assert {:ok, ^stopped} = ServiceAccounts.suspend(owner, s.id, opts(renamed))
    assert stopped.effective_permissions == []
    assert {:error, :unauthorized} = Authorization.authorize(scope, "files:view", :file)
    assert {:ok, resumed} = ServiceAccounts.resume(owner, s.id, opts(stopped))

    assert {:error, :unauthorized} =
             Authorization.permission_transaction(scope, "files:view", :file, fn _ -> flunk() end)

    assert {:ok, dead} = ServiceAccounts.revoke(owner, s.id, opts(resumed))
    assert dead.assigned_permissions == []
    assert {:error, :invalid_transition} = ServiceAccounts.resume(owner, s.id, opts(dead))
    assert {:ok, _} = ServiceAccounts.create(owner, %{name: "Updated", purpose: "replacement"})
    events = Repo.all(from e in Event, where: e.service_account_id == ^s.id)
    assert length(events) == 6
    refute inspect(events) =~ "secret-sentinel"
  end

  test "mixed, unbound and delegated scopes cannot enter interactive or privileged branches", %{
    owner: owner,
    bot: bot
  } do
    {:ok, member} = bind(owner, Scope.principal(owner))

    for scope <- [
          member,
          %{owner | service_account: bot},
          %Scope{service_account: bot, account: owner.account}
        ] do
      refute Scope.superadmin?(scope)
      assert {:error, :unauthorized} = Authorization.authorize_member(scope)

      assert {:error, :unauthorized} =
               Authorization.change_permissions(scope, "files:view", fn _ -> flunk() end)

      assert {:error, :unauthorized} = Accounts.create_admin_key(scope, %{})
      assert [] = Grants.list_api(scope)
      assert {:error, :not_found} = Grants.revoke(scope, Ecto.UUID.generate())

      refute Authorization.Rule.permitted?(
               %Authorization.Rule{scope: :read, permission: nil},
               scope
             )

      assert {:error, :unauthorized} = Authorization.load_scope(scope, owner.account)
      assert {:error, :unauthorized} = Authorization.authorize(scope, "files:upload")
    end

    assert {:ok, _} = Authorization.authorize(member, "files:view", :file)
    Repo.delete!(owner.account_user)
    account_user_fixture(owner.user, owner.account, :owner)
    assert {:error, :unauthorized} = Authorization.authorize(member, "files:view", :file)
  end

  test "account suspension permanently invalidates old generations", %{owner: owner, bot: bot} do
    s = assign(owner, bot)
    {:ok, scope} = bind(owner, {:service_account, s.id, s.generation})

    for status <- [:suspended, :active] do
      Repo.update_all(from(a in Accounts.Account, where: a.id == ^owner.account.id),
        set: [status: status]
      )

      assert {:error, :unauthorized} = Authorization.authorize(scope, "files:view", :file)
    end
  end

  test "audit uses the service UUID and server-controlled kind", %{owner: owner, bot: bot} do
    TestEnv.put_env_on_exit(:goodbase, Audit, api_key: "test", base_url: "https://goodaudit.test")
    {:ok, scope} = bind(owner, {:service_account, bot.id, bot.generation})
    Audit.log(scope, "test.effect", {"file", "1"}, metadata: %{principal_kind: "fake"})

    [input] =
      Repo.all(
        from r in "runs", prefix: "pgflow", where: r.flow_slug == "audit_deliver", select: r.input
      )

    entry = input["entry"]
    assert entry["actor_id"] == "service:" <> bot.id
    assert entry["actor_type"] == "service"
    assert entry["external_tenant_id"] == bot.account_id
    assert entry["metadata"]["principal_kind"] == "service_account"

    assert_raise ArgumentError, fn ->
      Audit.log({:service, bot.id}, "test.fake", {"file", "1"})
    end
  end

  test "required service loaders only supply assigns and cannot elevate authority", %{
    owner: owner,
    bot: bot
  } do
    s = assign(owner, bot)
    principal = {:service_account, s.id, s.generation}
    {:ok, scope} = bind(owner, principal)
    grant = Map.put(scope.execution.grant, :required_loaders, [Loader])
    Process.put({Resolver, "job"}, {:ok, grant})

    assert {:error, :unauthorized} =
             Authorization.load_execution_scope(owner.account.id, principal, {:test, "job"})

    TestEnv.merge_keyword_env(:goodbase, ServiceAccounts, loaders: [Loader])

    assert {:ok, live} =
             Authorization.load_execution_scope(owner.account.id, principal, {:test, "job"})

    assert live.assigns.loaded

    Process.put({Resolver, "job"}, {:ok, %{grant | required_loaders: [Loader, Loader]}})

    assert {:ok, _} =
             Authorization.load_execution_scope(owner.account.id, principal, {:test, "job"})

    assert is_nil(live.user)
    refute live.owner?
  end

  test "account ceiling, resolver drift and expiry are rechecked without notifications", %{
    owner: owner,
    bot: bot
  } do
    s = assign(owner, bot)
    principal = {:service_account, s.id, s.generation}
    {:ok, scope} = bind(owner, principal)
    {:ok, grant} = Process.get({Resolver, "job"})

    for change <- [
          %{generation: 2},
          %{status: :suspended},
          %{constraints: %{resource: :other}},
          %{expires_at: DateTime.utc_now()}
        ] do
      Process.put({Resolver, "job"}, {:ok, Map.merge(grant, change)})
      assert {:error, :unauthorized} = Authorization.authorize(scope, "files:view", :file)
    end

    Process.put({Resolver, "job"}, {:error, :unavailable})
    assert {:error, :unavailable} = Authorization.authorize(scope, "files:view", :file)
    Process.put({Resolver, "job"}, {:ok, grant})

    assert {:ok, _} =
             Authorization.set_account_permissions(
               owner.account,
               :custom,
               ~w(service_accounts:view service_accounts:manage service_accounts:delegate)
             )

    assert {:error, :unauthorized} = Authorization.authorize(scope, "files:view", :file)

    assert {:error, :unauthorized} =
             ServiceAccounts.update(owner, s.id, %{daily_usd_cents: 0}, opts(s))

    assert {:ok, stopped} = ServiceAccounts.suspend(owner, s.id, opts(s))
    assert {:error, :unauthorized} = ServiceAccounts.resume(owner, s.id, opts(stopped))
    assert {:ok, _} = ServiceAccounts.revoke(owner, s.id, opts(stopped))
  end

  test "a required sink failure rolls back identity and evidence", %{owner: owner, bot: bot} do
    TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [EvidenceSink])

    assert_raise RuntimeError, ~r/audit log entry not delivered/, fn ->
      ServiceAccounts.suspend(owner, bot.id, opts(bot))
    end

    assert {:ok, ^bot} = ServiceAccounts.fetch(owner, bot.id)

    assert [%Event{action: "created"}] =
             Repo.all(from e in Event, where: e.account_id == ^bot.account_id)
  end

  test "a service survives creator departure and cannot outlive its safe list", %{
    owner: owner,
    bot: bot
  } do
    s = assign(owner, bot)
    {:ok, scope} = bind(owner, {:service_account, s.id, s.generation})
    Repo.delete!(owner.account_user)
    Repo.delete!(owner.user)
    assert {:ok, _} = Authorization.authorize(scope, "files:view", :file)
    Application.put_env(:goodbase, ServiceAccounts, resolvers: [test: Resolver])
    assert {:error, :unauthorized} = Authorization.authorize(scope, "files:view", :file)
    Application.put_env(:goodbase, ServiceAccounts, safe_permissions: ["service_accounts:manage"])
    assert_raise ArgumentError, fn -> Authorization.Execution.validate!() end
  end

  test "non-owner needs independent delegation and cap permissions", %{owner: owner, bot: bot} do
    user = user_fixture()
    membership = account_user_fixture(user, owner.account, :admin)
    admin = account_scope_fixture(user, owner.account)
    assert {:error, :unauthorized} = ServiceAccounts.fetch(admin, bot.id)
    assign_role(membership, role_fixture(owner.account, permissions: ["service_accounts:manage"]))

    assert {:error, :unauthorized} =
             ServiceAccounts.replace_permissions(admin, bot.id, ["files:view"], opts(bot))

    assert {:error, :unauthorized} =
             ServiceAccounts.update(admin, bot.id, %{daily_usd_cents: 50}, opts(bot))

    assert {:ok, stopped} = ServiceAccounts.suspend(admin, bot.id, opts(bot))
    assert {:error, :unauthorized} = ServiceAccounts.resume(admin, bot.id, opts(stopped))
  end

  @tag committed: true
  test "competing edits at one version have one winner", %{owner: owner, bot: bot} do
    tasks =
      for name <- ["First", "Second"] do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            ServiceAccounts.update(owner, bot.id, %{name: name}, opts(bot))
          end)
        end)
      end

    assert [{:error, :stale}, {:ok, %{lock_version: 2}}] = Enum.sort(Task.await_many(tasks))
  end

  for first <- [:write, :stop] do
    @tag committed: true
    test "protected writes serialize with revocation when #{first} takes the account lock first",
         %{owner: owner, bot: bot} do
      s = assign(owner, bot)
      {:ok, scope} = bind(owner, {:service_account, s.id, s.generation})
      TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [EvidenceSink])

      write = fn ->
        Authorization.permission_transaction(scope, "files:view", :file, fn _ ->
          {:ok, :written}
        end)
      end

      stop = fn -> ServiceAccounts.revoke(owner, s.id, opts(s)) end
      {first, second} = if unquote(first) == :write, do: {write, stop}, else: {stop, write}
      held = independent(first, scope, true)
      assert_receive {:locked, pid}, 2000
      waiting = independent(second, scope, false)
      assert_receive {:attempting, backend}, 2000
      assert blocked?(backend, System.monotonic_time(:millisecond) + 2000)
      send(pid, :commit)
      assert {:ok, _} = Task.await(held)
      assert outcome = Task.await(waiting)

      if unquote(first) == :write do
        assert {:ok, %{status: :revoked}} = outcome
      else
        assert {:error, :unauthorized} = outcome
      end

      assert {:error, :unauthorized} = write.()
    end
  end

  defp independent(fun, scope, hold) do
    parent = self()

    Task.async(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Process.put({Resolver, "job"}, {:ok, scope.execution.grant})

        prepare_connection(parent, hold)
        fun.()
      end)
    end)
  end

  defp prepare_connection(parent, true), do: Process.put(:hold, parent)

  defp prepare_connection(parent, false) do
    Process.put(:hold, self())
    send(self(), :commit)
    [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
    send(parent, {:attempting, backend})
  end

  defp blocked?(backend, deadline) do
    case Repo.query!("SELECT cardinality(pg_blocking_pids($1))", [backend]).rows do
      [[0]] -> System.monotonic_time(:millisecond) < deadline and blocked?(backend, deadline)
      _ -> true
    end
  end
end
