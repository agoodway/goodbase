defmodule GoodBase.Runtime.Production.CollectorTest do
  use GoodBaseWeb.ConnCase, async: false

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Scope
  alias GoodBase.AccountsFixtures
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Collector, History, Policy, TenantGrant}
  alias GoodBase.Runtime.SettingsSave
  alias GoodBaseWeb.{AccountSettingsLive, AccountUserFormComponent}
  alias Phoenix.LiveView.Socket

  @start [:phoenix, :live_view, :handle_event, :start]
  @stop [:phoenix, :live_view, :handle_event, :stop]
  @query [:goodbase, :repo, :query]
  @private "private-marker"

  setup tags do
    {scenario, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)

    sessions =
      for _ <- 1..2 do
        login = register_and_log_in_user(%{conn: build_conn()})
        Map.put(SettingsSave.connect(login), :user, login.user)
      end

    accounts = Enum.zip_with(scenario.policy[:accounts], sessions, &%{&1 | id: &2.account.id})
    [a, b] = accounts
    failure = %{id: "failure", kind: :liveview_exception, link: :existing}
    accounts = [%{a | rules: [failure]}, b]
    {:ok, policy} = Policy.parse(Keyword.put(scenario.policy, :accounts, accounts))
    runtime = scenario.trigger.runtime_id
    opts = [policy: policy, runtime_id: runtime]

    writer =
      start_supervised!(
        {History,
         [capacity: Map.get(tags, :capacity, 512), grace_ms: 0, utc: fn -> scenario.now end] ++
           opts}
      )

    sources = %{pin: fn -> Policy.pin(policy) end, ledger_ready: fn -> :ok end}

    tenants =
      for {session, principal, action} <-
            Enum.zip([sessions, scenario.principals, ["a.save", "b.save"]]) do
        id = session.account.id

        lease =
          start_supervised!({Lease, policy: policy, account_id: id, sources: sources}, id: id)

        aliases = %{
          {"GoodBaseWeb.AccountSettingsLive", "save"} => action,
          {"GoodBaseWeb.AccountUserFormComponent", "save"} => "member.save"
        }

        {:ok, binding} = History.bind(writer, id, lease, aliases)

        grant = fn op ->
          grant(policy, %{principal | account_id: id}, runtime, op, scenario.now)
        end

        Map.merge(session, %{
          lease: lease,
          binding: binding,
          writer: writer,
          list: grant.(:observations),
          get: grant.(:observation)
        })
      end

    [a, b] = tenants
    bindings = Map.new(tenants, &{&1.account.id, {&1.lease, &1.binding}})
    collector = start_supervised!({Collector, [bindings: bindings] ++ opts})
    %{a: a, b: b, collector: collector}
  end

  defp grant(policy, principal, runtime, operation, now) do
    pin = Policy.pin(policy)

    request =
      TenantGrant.bind(
        %{
          deployment: pin.deployment,
          operation: operation,
          reason: :investigation,
          runtime_id: runtime
        },
        principal
      )

    {:ok, grant} = TenantGrant.read(policy, pin, request, principal, now)
    grant
  end

  defp list(tenant) do
    assert {:ok, page} = History.list(tenant.writer, tenant.list)
    page.observations
  end

  defp detail(tenant) do
    assert [row] = list(tenant)
    assert {:ok, detail} = History.get(tenant.writer, tenant.get, row.observation_id)
    detail
  end

  test "two connected saves have independent actions, roots and same-process query edges", %{
    a: a,
    b: b
  } do
    SettingsSave.save(a)
    assert list(b) == []
    SettingsSave.save(b)
    left = detail(a)
    right = detail(b)
    assert left.action == "a.save"
    assert right.action == "b.save"
    refute left.root_id == right.root_id
    assert {:error, :not_found} = History.get(a.writer, a.get, right.observation_id)

    for cut <- [left, right] do
      assert %{phase: "stop", duration_us: duration} = cut.terminal
      assert duration > 0

      assert [%{"phase" => "start"} = first, %{"phase" => "stop"}] =
               Enum.filter(cut.events, &(&1["kind"] == "lv.event"))

      queries = Enum.filter(cut.events, &(&1["kind"] == "db.query"))
      assert queries != []

      assert Enum.all?(
               queries,
               &(&1["parent_span_id"] == first["span_id"] and is_integer(&1["duration_us"]))
             )

      assert Enum.all?(cut.events, &(&1["root_id"] == cut.root_id))

      for private <- [
            a.account.id,
            b.account.id,
            a.user.id,
            b.user.id,
            "America/Chicago",
            "GoodBase",
            "Runtime private fixture",
            "time_zone",
            "params",
            "shape"
          ] do
        refute Jason.encode!(cut.events) =~ private
      end
    end
  end

  defp metadata(tenant) do
    member = Accounts.get_account_user(tenant.user, tenant.account)
    scope = %Scope{user: tenant.user, account_user: member, account: tenant.account}

    socket = %Socket{
      root_pid: self(),
      transport_pid: self(),
      view: AccountSettingsLive,
      assigns: %{current_account: tenant.account, current_scope: scope}
    }

    %{
      socket: socket,
      event: "save",
      telemetry_span_context: make_ref(),
      params: %{secret: @private}
    }
  end

  defp emit(event, measurements, metadata) do
    handler = Enum.find(:telemetry.list_handlers(event), &(&1.id == Collector))
    if handler, do: handler.function.(event, measurements, metadata, handler.config)
  end

  defp query do
    emit(
      @query,
      %{total_time: System.convert_time_unit(20, :microsecond, :native)},
      %{
        type: :ecto_sql_query,
        repo: GoodBase.Repo,
        query: "SELECT '" <> @private <> "'",
        result: {:ok, @private},
        params: [@private],
        source: @private
      }
    )
  end

  test "unbound, disconnected, mixed, locked and mismatched terminals cannot seal", %{a: a, b: b} do
    meta = metadata(a)
    other = metadata(b)
    scope = meta.socket.assigns.current_scope

    for invalid <- [
          put_in(meta.socket.transport_pid, nil),
          put_in(meta.socket.parent_pid, self()),
          put_in(meta.socket.root_pid, a.view.pid),
          put_in(meta.socket.assigns.current_account, b.account),
          put_in(meta.socket.assigns[:current_user], b.user),
          put_in(meta.socket.assigns.current_scope, nil),
          put_in(meta.socket.assigns.current_scope.account_user, nil),
          put_in(meta.socket.assigns.current_scope.user, b.user),
          put_in(meta.socket.assigns.current_scope.impersonator, %{}),
          put_in(meta.socket.assigns.current_scope.service_credential, %{}),
          put_in(meta.socket.assigns.current_scope.user.confirmed_at, nil),
          put_in(meta.socket.assigns.current_scope.account_user.locked_at, DateTime.utc_now())
        ] do
      emit(@start, %{}, invalid)
      query()
      emit(@stop, %{duration: 1}, invalid)
    end

    assert {:ok, %{losses: losses}} = History.list(a.writer, a.list)
    assert losses == %{}
    alternate = AccountsFixtures.account_user_fixture(b.user, a.account)
    switched = %{scope | user: b.user, account_user: alternate}

    for invalid <- [
          other,
          %{meta | telemetry_span_context: make_ref()},
          put_in(meta.socket.assigns.current_scope, switched)
        ] do
      emit(@start, %{}, meta)
      query()
      emit(@stop, %{duration: 1}, invalid)
      emit(@stop, %{duration: 1}, meta)
    end

    assert list(a) == []
    assert list(b) == []
  end

  test "an opted-in exception resolves to its exact tenant and terminal in either handler order",
       %{a: a, b: b} do
    tenant = %{deployment: "shop-prod", account_id: a.account.id}
    assert Collector.Callback.available?(tenant)
    refute Collector.Callback.available?(%{tenant | account_id: b.account.id})
    refute Collector.Callback.available?(%{tenant | deployment: "other"})

    meta = metadata(a)
    span = meta.telemetry_span_context
    emit(@start, %{}, meta)
    assert :error = Collector.Callback.failure_reference(make_ref())
    assert {:ok, ^tenant, failure} = Collector.Callback.failure_reference(span)
    emit([:phoenix, :live_view, :handle_event, :exception], %{duration: 1}, meta)
    assert {:ok, ^tenant, ^failure} = Collector.Callback.failure_reference(span)
    cut = detail(a)
    assert failure.trigger_event_id == cut.terminal.event_id
    assert failure.root_id == cut.root_id
    assert failure.epoch == a.binding.epoch
    assert failure.runtime_id == a.get.binding.runtime_id

    emit(@start, %{}, meta)
    stop_supervised!(a.account.id)
    assert :error = Collector.Callback.failure_reference(span)
    refute Collector.Callback.available?(tenant)
  end

  if Code.ensure_loaded?(Module.concat(["GoodBase", "Issues", "IncidentLinkFixture"])) do
    test "the configured provider links the exact exception captured by Issues", %{a: a} do
      fixture = Module.concat(["GoodBase", "Issues", "IncidentLinkFixture"])
      local = fixture.local()
      tenant = %{deployment: "shop-prod", account_id: a.account.id}

      meta =
        Map.merge(metadata(a), %{
          kind: :error,
          reason: RuntimeError.exception("failure"),
          stacktrace: []
        })

      emit(@start, %{}, meta)
      emit([:phoenix, :live_view, :handle_event, :exception], %{duration: 1}, meta)
      assert :ok = fixture.exception(meta)
      assert [occurrence] = local.ids.(a.account.id)
      cut = detail(a)

      failure = %{
        runtime_id: a.get.binding.runtime_id,
        epoch: a.binding.epoch,
        root_id: cut.root_id,
        trigger_event_id: cut.terminal.event_id
      }

      request = %{
        incident_id: Ecto.UUID.generate(),
        rule_id: "failure",
        triggered_at: DateTime.utc_now(),
        target: {:existing, failure}
      }

      assert {:ok, {:linked, ^occurrence}} =
               GoodBase.Repo.transaction(fn -> local.sink.attach(tenant, request) end)
    end
  end

  test "paused writer cannot block scoped queries and exception metadata stays private", %{a: a} do
    meta = metadata(a)
    :sys.suspend(a.writer)

    try do
      query()
      emit(@start, %{}, meta)
      Task.async(&query/0) |> Task.await()
      query()

      emit(
        [:phoenix, :live_view, :handle_event, :exception],
        %{duration: 1},
        Map.merge(meta, %{reason: @private, stacktrace: [@private]})
      )

      query()
    after
      :sys.resume(a.writer)
    end

    cut = detail(a)

    assert [_, %{"kind" => "db.query", "duration_us" => 20}, %{"phase" => "exception"}] =
             cut.events

    refute Jason.encode!(cut.events) =~ @private
  end

  test "component actions resolve under their own module", %{a: a} do
    meta = Map.put(metadata(a), :component, AccountUserFormComponent)
    emit([:phoenix, :live_component, :handle_event, :start], %{}, meta)
    query()
    emit([:phoenix, :live_component, :handle_event, :stop], %{duration: 1}, meta)
    assert %{action: "member.save", kind: "lv.component_event", events: [_, _, _]} = detail(a)
  end

  @tag capacity: 1
  test "full ingress sheds the terminal and the dropped frame cannot leak into later queries", %{
    a: a,
    b: b
  } do
    meta = metadata(a)
    :sys.suspend(a.writer)

    try do
      emit(@start, %{}, meta)
      query()
      emit(@stop, %{duration: 1}, meta)
      query()
    after
      :sys.resume(a.writer)
    end

    assert {:ok, %{observations: [], losses: %{ingress_busy: 2}}} = History.list(a.writer, a.list)
    assert {:ok, %{losses: losses}} = History.list(b.writer, b.list)
    assert losses == %{}
  end

  test "repair invalidates interrupted spans before accepting fresh events", %{
    a: a,
    collector: collector
  } do
    meta = metadata(a)
    emit(@start, %{}, meta)
    :ok = :telemetry.detach(Collector)
    send(collector, :check)
    :sys.get_state(collector)
    query()
    emit(@stop, %{duration: 1}, meta)
    assert {:ok, %{observations: [], losses: %{handler_down: 1}}} = History.list(a.writer, a.list)
    SettingsSave.save(a)
    assert detail(a).action == "a.save"
  end

  test "lease loss cancels in-flight work without disabling the other account", %{a: a, b: b} do
    meta = metadata(a)
    emit(@start, %{}, meta)
    stop_supervised!(a.account.id)
    query()
    emit(@stop, %{duration: 1}, meta)
    SettingsSave.save(a)
    assert {:error, :not_found} = History.list(a.writer, a.list)
    SettingsSave.save(b)
    assert detail(b).action == "b.save"
    stop_supervised!(Collector)

    for name <- [@query, @start, @stop] do
      refute Enum.any?(:telemetry.list_handlers(name), &(&1.id == Collector))
    end
  end
end
