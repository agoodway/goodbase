defmodule GoodBase.InstrumentationTest do
  use ExUnit.Case, async: false
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}
  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.{Authorization, DataCase, ServiceAccounts, TestEnv}
  alias GoodBase.Instrumentation, as: I
  alias GoodBase.ServiceAccounts.Credentials

  defmodule Resolver do
    @behaviour GoodBase.Authorization.Execution
    @impl true
    def resolve_execution(ref), do: Process.get({__MODULE__, ref}, {:error, :unauthorized})
    @impl true
    def authorize_resource(_, _, _, _), do: {:error, :unauthorized}
  end

  @start [:goodbase, :operation, :start]
  @stop [:goodbase, :operation, :stop]
  @exception [:goodbase, :operation, :exception]
  @diagnostic [:goodbase, :operation, :classifier_error]

  setup do
    ref = :telemetry_test.attach_event_handlers(self(), [@start, @stop, @exception, @diagnostic])
    on_exit(fn -> :telemetry.detach(ref) end)
    %{ref: ref}
  end

  test "nested invocations restore the parent and preserve failures without leaking them", %{
    ref: ref
  } do
    Logger.metadata(request_id: "request-42", goodbase_correlation_id: "request-42")
    scope = %GoodBase.Accounts.Scope{impersonator: %GoodBase.Accounts.User{}}

    result =
      I.operation(scope, "orders.place", fn ->
        parent = I.current_operation_id()
        assert_received {@start, ^ref, %{system_time: _}, %{operation_id: ^parent}}

        assert_raise RuntimeError, "private", fn ->
          I.operation(nil, "orders.place", fn -> raise "private" end)
        end

        assert_received {@exception, ^ref, %{duration: _},
                         %{
                           kind: :error,
                           parent_operation_id: ^parent,
                           operation_id: child,
                           correlation_id: "request-42",
                           impersonating?: true
                         } = metadata}

        refute inspect(metadata) =~ "private"
        assert parent != child
        assert I.current_operation_id() == parent
        {:ok, "private"}
      end)

    assert result == {:ok, "private"}
    assert_received {@stop, ^ref, _, %{outcome: :success} = metadata}
    refute inspect(metadata) =~ "private"
    refute I.current_operation_id()
  end

  test "preserves the original stack and never forwards a client request header", %{ref: ref} do
    Logger.metadata(request_id: "private-header-value-1234")

    try do
      I.operation(nil, "op", &fail_operation/0)
      flunk("expected a failure")
    rescue
      RuntimeError -> assert [{__MODULE__, :fail_operation, 0, _} | _] = __STACKTRACE__
    end

    assert_received {@start, ^ref, _, %{correlation_id: nil}}
    assert_received {@exception, ^ref, _, %{correlation_id: nil}}
  end

  defp fail_operation, do: raise("private")

  test "operation names and trusted request IDs have separate ASCII limits", %{ref: ref} do
    name = "a_9." <> String.duplicate("b", 76)
    id = String.duplicate("X9_.:@+-", 16)
    Logger.metadata(request_id: id, goodbase_correlation_id: id)
    I.operation(nil, name, fn -> :ok end)
    assert_received {@start, ^ref, _, %{name: ^name, correlation_id: ^id}}

    for invalid <- ["", ".a", "a.", "a..b", "A", "a-b", <<255>>, name <> "x"] do
      I.operation(nil, invalid, fn -> :ok end)
      assert_received {@start, ^ref, _, %{name: "other", correlation_id: ^id}}
    end

    for invalid <- ["", "a/b", "a\n", <<255>>, id <> "x"] do
      Logger.metadata(request_id: invalid, goodbase_correlation_id: invalid)
      I.operation(nil, name, fn -> :ok end)
      assert_received {@start, ^ref, _, %{name: ^name, correlation_id: nil}}
    end
  end

  test "native duration brackets only the callback on return and raise", %{ref: ref} do
    id = make_ref()
    :ok = :telemetry.attach(id, @start, &__MODULE__.slow_start/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    classify = fn _ ->
      send(self(), {:classifying, System.monotonic_time()})
      Process.sleep(5)
      :success
    end

    for phase <- [@stop, @exception] do
      run = fn ->
        I.operation(nil, "timed", [classify: classify], fn ->
          entered = System.monotonic_time()
          Process.sleep(2)
          send(self(), {:inside, System.monotonic_time() - entered})
          if phase == @exception, do: raise("failure"), else: :ok
        end)
      end

      if phase == @exception, do: assert_raise(RuntimeError, run), else: run.()
      finished = System.monotonic_time()
      assert_received {:ready, ready}
      assert_received {:inside, minimum}
      assert_received {^phase, ^ref, %{duration: duration}, _}
      assert duration >= minimum
      assert duration <= finished - ready

      if phase == @stop do
        assert_received {:classifying, timestamp}
        assert duration <= timestamp - ready
      end
    end
  end

  def slow_start(_, _, _, pid) do
    Process.sleep(5)
    send(pid, {:ready, System.monotonic_time()})
  end

  test "unsupported classifier results stay local", %{ref: ref} do
    result = {:error, "private"}
    assert ^result = I.operation(nil, "work", [classify: &Function.identity/1], fn -> result end)
    assert_received {@diagnostic, ^ref, %{count: 1}, metadata}
    assert metadata == %{}
    assert_received {@stop, ^ref, _, %{outcome: :unknown} = stop}
    refute inspect(stop) =~ "private"
    refute_received {@diagnostic, ^ref, _, _}
    refute_received {@stop, ^ref, _, _}
  end

  test "dispatch and classification do not recursively measure themselves", %{ref: ref} do
    id = make_ref()
    :ok = :telemetry.attach(id, @start, &__MODULE__.subscriber/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    classifier = fn _ -> I.operation(nil, "nested", fn -> throw(:broken) end) end

    assert :ok =
             I.operation(nil, String.duplicate("x", 81), [classify: classifier], fn -> :ok end)

    assert_received :called
    assert_received {@diagnostic, ^ref, %{count: 1}, diagnostic}
    assert diagnostic == %{}
    refute_received {@diagnostic, ^ref, _, _}
    refute_received {@start, ^ref, _, %{name: "nested"}}
    refute_received {@exception, ^ref, _, _}
    assert_received {@stop, ^ref, _, %{name: "other", outcome: :unknown}}
    refute_received {@stop, ^ref, _, _}

    assert :queued =
             I.operation(nil, "work", [classify: fn _ -> :accepted end], fn -> :queued end)

    assert_received {@stop, ^ref, _, %{outcome: :accepted}}
  end

  def subscriber(_, _, _, pid) do
    I.operation(nil, "nested", fn -> send(pid, :called) end)
  end

  test "throw, exit and untrappable kill never emit success", %{ref: ref} do
    assert catch_throw(I.operation(nil, "op", fn -> throw(:reason) end)) == :reason
    assert catch_exit(I.operation(nil, "op", fn -> exit(:reason) end)) == :reason
    assert_received {@exception, ^ref, _, %{kind: :throw}}
    assert_received {@exception, ^ref, _, %{kind: :exit}}

    {pid, monitor} =
      spawn_monitor(fn -> I.operation(nil, "killed", fn -> Process.exit(self(), :kill) end) end)

    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert_received {@start, ^ref, _, %{name: "killed"}}
    refute_received {@stop, ^ref, _, _}
    refute I.current_operation_id()
  end

  defp member_scope do
    [account, user, member] = for _ <- 1..3, do: Ecto.UUID.generate()

    scope = %Scope{
      account: %Account{id: account},
      user: %User{id: user},
      account_user: %AccountUser{id: member, account_id: account, user_id: user}
    }

    {scope, [account, user, member]}
  end

  defp matches?(ids), do: apply(I, :current_scope_matches?, [I.current_operation_id() | ids])

  test "only the current operation and its exact membership match" do
    {scope, [account, user, member] = ids} = member_scope()
    other = Ecto.UUID.generate()

    id =
      I.operation(scope, "op", fn ->
        id = I.current_operation_id()
        assert matches?(ids)
        refute matches?([other, user, member])
        refute matches?([account, other, member])
        refute matches?([account, user, other])
        refute I.current_scope_matches?(other, account, user, member)
        refute I.current_scope_matches?(nil, account, user, member)

        refute Task.await(
                 Task.async(fn -> I.current_scope_matches?(id, account, user, member) end)
               )

        id
      end)

    refute I.current_scope_matches?(id, account, user, member)
    refute I.current_scope_matches?(nil, nil, nil, nil)
  end

  test "only privileged scopes also block the operations nested in them" do
    {scope, ids} = member_scope()
    privileged = [:impersonated, :admin, :service, :credential, :execution]
    other = Ecto.UUID.generate()

    for {name, change} <- [
          impersonated: %{impersonator: %{kind: :account, user: %User{}}},
          admin: %{admin_api_key: %{id: other, cross_account: true}},
          service: %{service_account: %GoodBase.Accounts.ServiceAccount{id: other}},
          credential: %{service_credential: %{kind: :api_key, id: other}},
          execution: %{execution: %{}},
          suspended: %{account: %{scope.account | status: :suspended}},
          locked: %{account_user: %{scope.account_user | locked_at: DateTime.utc_now()}},
          other_account: %{account_user: %{scope.account_user | account_id: other}},
          other_user: %{account_user: %{scope.account_user | user_id: other}},
          no_account: %{account: nil},
          no_user: %{user: nil},
          no_membership: %{account_user: nil}
        ] do
      I.operation(Map.merge(scope, change), "op", fn ->
        refute matches?(ids), "#{name} matched"

        I.operation(scope, "nested", fn ->
          assert matches?(ids) == name not in privileged, "nested in #{name}"
        end)
      end)
    end

    I.operation(nil, "op", fn ->
      refute matches?(ids)
      refute matches?([nil, nil, nil])
      I.operation(scope, "nested", fn -> assert matches?(ids) end)
    end)

    unsaved = %Scope{account: %Account{}, user: %User{}, account_user: %AccountUser{}}
    I.operation(unsaved, "op", fn -> refute matches?([nil, nil, nil]) end)
  end

  test "nested operations replace the identity and restore it on every exit" do
    {outer, outer_ids} = member_scope()
    {inner, inner_ids} = member_scope()

    I.operation(outer, "outer", fn ->
      parent = I.current_operation_id()

      check = fn ->
        assert matches?(inner_ids)
        refute matches?(outer_ids)
        refute apply(I, :current_scope_matches?, [parent | outer_ids])
      end

      for finish <- [
            fn -> :ok end,
            fn -> raise "failed" end,
            fn -> throw(:failed) end,
            fn -> exit(:failed) end
          ] do
        try do
          I.operation(inner, "inner", fn ->
            check.()
            finish.()
          end)
        catch
          _, _ -> :ok
        end

        assert I.current_operation_id() == parent
        assert matches?(outer_ids)
        refute matches?(inner_ids)
      end

      I.operation(nil, "inner", fn -> refute matches?(outer_ids) end)
      assert matches?(outer_ids)
    end)
  end

  test "subscribers can match every phase but never receive the identity" do
    {scope, ids} = member_scope()
    id = make_ref()
    events = [@start, @stop, @exception]
    :ok = :telemetry.attach_many(id, events, &__MODULE__.match_event/4, {self(), ids})
    on_exit(fn -> :telemetry.detach(id) end)

    I.operation(scope, "op", fn -> :ok end)
    assert_raise RuntimeError, fn -> I.operation(scope, "op", fn -> raise "failed" end) end

    for phase <- [:start, :stop, :start, :exception] do
      assert_received {:phase, ^phase, true, event}
      for value <- ids, do: refute(inspect(event, limit: :infinity) =~ value)
    end

    refute_received {:phase, _, _, _}
  end

  def match_event([_, _, phase], measurements, metadata, {pid, ids}) do
    matched = apply(I, :current_scope_matches?, [metadata.operation_id | ids])
    send(pid, {:phase, phase, matched, {measurements, metadata}})
  end

  describe "scopes from their real constructors" do
    setup tags do
      DataCase.setup_sandbox(tags)

      TestEnv.put_env_on_exit(:goodbase, ServiceAccounts,
        safe_permissions: ["files:view"],
        resolvers: [instrumentation: Resolver]
      )

      user = unconfirmed_user_fixture()
      [first, second] = for _ <- 1..2, do: membership(user)
      %{user: user, first: first, second: second}
    end

    test "an unconfirmed member matches without a query and switches with the inner scope", %{
      user: user,
      first: {_, first, first_ids},
      second: {_, second, second_ids}
    } do
      assert user.confirmed_at == nil
      id = make_ref()
      :ok = :telemetry.attach(id, [:goodbase, :repo, :query], &__MODULE__.query/4, self())
      on_exit(fn -> :telemetry.detach(id) end)

      I.operation(first, "outer", fn ->
        assert matches?(first_ids)

        I.operation(second, "inner", fn ->
          assert matches?(second_ids)
          refute matches?(first_ids)
        end)

        assert matches?(first_ids)
        refute matches?(second_ids)
      end)

      refute_received :query
    end

    test "privileged callers block fresh member scopes until they return or fail", %{
      user: user,
      first: {account, member, ids},
      second: {_, other, other_ids}
    } do
      ref = :telemetry_test.attach_event_handlers(self(), [@start])
      on_exit(fn -> :telemetry.detach(ref) end)

      for {name, scope} <- privileged_scopes(user, account, member), fail? <- [false, true] do
        impersonating? = name == :impersonation

        run = fn ->
          I.operation(scope, "privileged", fn ->
            assert_received {@start, ^ref, _, %{name: "privileged"} = event}
            assert event.impersonating? == impersonating?
            refute matches?(ids), "#{name} matched"

            I.operation(nil, "unscoped", fn ->
              I.operation(member, "member", fn ->
                assert_received {@start, ^ref, _, %{name: "member"} = event}
                assert event.impersonating? == impersonating?
                refute Map.has_key?(event, :blocked?)
                refute matches?(ids), "nested in #{name}"
              end)
            end)

            assert catch_throw(I.operation(member, "failed", fn -> throw(:failed) end)) == :failed

            I.operation(other, "other", fn ->
              refute matches?(other_ids), "after a failure in #{name}"
            end)

            if fail?, do: raise("failed")
          end)
        end

        I.operation(member, "outer", fn ->
          if fail?, do: assert_raise(RuntimeError, "failed", run), else: run.()
          assert matches?(ids), "#{name} kept its block"
          I.operation(other, "other", fn -> assert matches?(other_ids) end)
        end)
      end
    end

    test "subscribers see the nested member, or nobody under a privileged caller", %{
      user: user,
      first: {account, first, first_ids},
      second: {_, second, second_ids}
    } do
      # Built first, so the fixtures' own operations are not observed.
      privileged = privileged_scopes(user, account, first)
      id = make_ref()
      events = [@start, @stop, @exception]
      config = {self(), [first_ids, second_ids]}
      :ok = :telemetry.attach_many(id, events, &__MODULE__.match_nested/4, config)
      on_exit(fn -> :telemetry.detach(id) end)

      nest = fn outer ->
        assert_raise RuntimeError, fn ->
          I.operation(outer, "outer", fn ->
            I.operation(second, "inner", fn -> :ok end)
            I.operation(second, "inner", fn -> raise "failed" end)
          end)
        end

        for {name, phase} <- [
              {"outer", :start},
              {"inner", :start},
              {"inner", :stop},
              {"inner", :start},
              {"inner", :exception},
              {"outer", :exception}
            ] do
          assert_received {:nested, seen_name, seen_phase, matches}
          assert {seen_name, seen_phase} == {name, phase}
          {name, matches}
        end
      end

      for {name, matches} <- nest.(first) do
        assert matches == if(name == "outer", do: [true, false], else: [false, true])
      end

      for {kind, scope} <- privileged,
          {name, matches} <- nest.(scope) do
        assert matches == [false, false], "#{name} matched under #{kind}"
      end
    end
  end

  def query(_, _, _, pid), do: send(pid, :query)

  def match_nested([_, _, phase], _, metadata, {pid, memberships}) do
    matches =
      for ids <- memberships,
          do: apply(I, :current_scope_matches?, [metadata.operation_id | ids])

    send(pid, {:nested, metadata.name, phase, matches})
  end

  defp membership(user) do
    account = account_fixture()
    member = account_user_fixture(user, account)
    {account, account_scope_fixture(user, account), [account.id, user.id, member.id]}
  end

  defp privileged_scopes(user, account, member) do
    operator = superadmin_fixture()
    {key, _token} = admin_api_key_fixture(operator, cross_account: true)

    impersonator = %{
      kind: :installation,
      user: operator,
      account_user: nil,
      impersonation_id: Ecto.UUID.generate(),
      expires_at: DateTime.add(DateTime.utc_now(), 1, :hour)
    }

    {:ok, impersonation} =
      operator
      |> Scope.for_user()
      |> Scope.impersonate(user, impersonator)
      |> Authorization.load_scope(account)

    service = service_account_fixture(account)
    {credential, _token} = service_account_credential_fixture(service)
    {:ok, external} = Credentials.load_scope(service, account, credential)

    admin = Scope.for_admin_api_key(operator, key)

    [
      impersonation: impersonation,
      admin_key: admin,
      cross_account_admin_key: Scope.with_admin_account(admin, account),
      service_credential: external,
      service_execution:
        execution_scope(account, {:service_account, service.id, service.generation}, %{}),
      member_execution:
        execution_scope(account, {:membership, member.account_user.id}, %{user_id: user.id})
    ]
  end

  defp execution_scope(account, principal, attrs) do
    ref = Ecto.UUID.generate()

    grant =
      Map.merge(attrs, %{
        account_id: account.id,
        principal: principal,
        grant_id: Ecto.UUID.generate(),
        generation: 1,
        ceiling: ["files:view"],
        purpose: "Tests",
        constraints: %{}
      })

    Process.put({Resolver, ref}, {:ok, grant})
    binding = {:instrumentation, ref}
    {:ok, scope} = Authorization.load_execution_scope(account.id, principal, binding)
    scope
  end
end
