defmodule GoodBase.Runtime.Production.CollectorTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBase.AccountsFixtures
  alias GoodBase.AuthorizationFixtures
  alias GoodBase.Instrumentation
  alias GoodBase.Runtime.Production.Access.Lease

  alias GoodBase.Runtime.Production.{
    Collector,
    EventBuffer,
    Fields,
    OperationDetail,
    Policy,
    TenantGrant
  }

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
        Map.merge(SettingsSave.connect(login), login)
      end

    accounts = Enum.zip_with(scenario.policy[:accounts], sessions, &%{&1 | id: &2.account.id})
    [a, b] = accounts
    a = if tags[:capture_invite], do: Map.put(a, :capture_units, ["members.add"]), else: a
    failure = %{id: "failure", kind: :liveview_exception, link: :existing}

    accounts =
      for {account, action} <- [{%{a | rules: [failure]}, "a.save"}, {b, "b.save"}] do
        Map.put(account, :aliases, %{
          {"GoodBaseWeb.AccountSettingsLive", "save"} => action,
          {"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add"
        })
      end

    {:ok, policy} = Policy.parse(Keyword.put(scenario.policy, :accounts, accounts))
    runtime = scenario.trigger.runtime_id
    opts = [policy: policy, runtime_id: runtime]

    sources = %{pin: fn -> Policy.pin(policy) end, ledger_ready: fn -> :ok end}
    lease = start_supervised!({Lease, policy: policy, sources: sources})

    writer =
      start_supervised!(
        {EventBuffer,
         [
           lease: lease,
           capacity: Map.get(tags, :capacity, 512),
           grace_ms: 0,
           utc: fn -> scenario.now end
         ] ++ opts}
      )

    for account <- accounts, do: move_anchor(writer, account.id, Map.get(tags, :anchor_offset, 0))

    tenants =
      for {session, principal} <- Enum.zip(sessions, scenario.principals) do
        id = session.account.id
        {:ok, binding} = EventBuffer.bind(writer, id)

        grant = fn op ->
          grant(policy, %{principal | account_id: id}, runtime, op, scenario.now)
        end

        Map.merge(session, %{
          binding: binding,
          writer: writer,
          list: grant.(:observations),
          get: grant.(:observation)
        })
      end

    [a, b] = tenants
    collector = start_supervised!({Collector, [buffer: writer] ++ opts})
    %{a: a, b: b, collector: collector}
  end

  # Producers read the boot's UTC anchor with the settings an account binds with.
  defp move_anchor(writer, id, seconds) do
    %{bindings: table} = EventBuffer.source(writer)
    [{key, shared}] = :ets.lookup(table, {:settings, id})
    :ets.insert(table, {key, Map.update!(shared, :anchor_us, &(&1 + seconds * 1_000_000))})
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
    assert {:ok, page} = EventBuffer.list(tenant.writer, tenant.list)
    page.observations
  end

  defp detail(tenant) do
    assert [row] = list(tenant)
    assert {:ok, detail} = EventBuffer.get(tenant.writer, tenant.get, row.observation_id)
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
    assert {:error, :not_found} = EventBuffer.get(a.writer, a.get, right.observation_id)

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

    assert {:ok, %{losses: losses}} = EventBuffer.list(a.writer, a.list)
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

  test "a terminal must repeat every identity field of its start", %{a: a} do
    meta = Map.put(metadata(a), :component, AccountUserFormComponent)

    [start, stop] =
      for phase <- [:start, :stop], do: [:phoenix, :live_component, :handle_event, phase]

    other = spawn(fn -> :ok end)

    changes = [
      {stop, %{meta | telemetry_span_context: make_ref()}},
      {stop, put_in(meta.socket.transport_pid, other)},
      {stop, put_in(meta.socket.view, __MODULE__)},
      {stop, %{meta | component: __MODULE__}},
      {stop, %{meta | event: "validate"}},
      {stop, put_in(meta.socket.assigns.current_scope.account_user.id, Ecto.UUID.generate())},
      {@stop, meta}
    ]

    for {terminal, changed} <- changes do
      emit(start, %{}, meta)
      frame = inspect(Process.get({Collector.Callback, :frame}), limit: :infinity)
      for private <- [a.account.id, a.user.id, "AccountUserForm"], do: refute(frame =~ private)
      emit(terminal, %{duration: 1}, changed)
    end

    assert {:ok, %{observations: [], losses: losses}} = EventBuffer.list(a.writer, a.list)
    assert losses == %{context_lost: length(changes)}
  end

  test "members without canonical IDs are ignored before any loss is charged", %{a: a} do
    meta = metadata(a)
    scope = meta.socket.assigns.current_scope

    for id <- [nil, "member", String.upcase(scope.account_user.id), scope.account_user.id <> "\n"] do
      invalid = put_in(meta.socket.assigns.current_scope.account_user.id, id)
      emit(@start, %{}, invalid)
      emit(@stop, %{duration: 1}, invalid)
    end

    assert {:ok, %{observations: [], losses: losses}} = EventBuffer.list(a.writer, a.list)
    assert losses == %{}
  end

  test "every opaque ID of a callback is drawn independently", %{a: a} do
    meta = metadata(a)

    roots =
      for _ <- 1..20 do
        emit(@start, %{}, meta)
        {:ok, _, failure} = Collector.Callback.failure_reference(meta.telemetry_span_context)
        frame = Process.get({Collector.Callback, :frame})
        [failure.root_id, failure.trigger_event_id, frame.span, frame.emitter]
      end

    for ids <- roots, {id, prefix} <- Enum.zip(ids, ~w(root_ ev_ sp_ em_)) do
      assert Fields.id?(id, prefix)
    end

    values = roots |> List.flatten() |> Enum.map(&(&1 |> String.split("_") |> List.last()))
    assert Enum.uniq(values) == values
  end

  test "opaque IDs use each random byte once and only for the binding that drew it", %{a: a} do
    key = {Collector.Callback, :identifiers}
    meta = metadata(a)

    draw = fn ->
      emit(@start, %{}, meta)
      frame = Process.get({Collector.Callback, :frame})
      {_, failure} = frame.failure
      [frame.root, frame.span, frame.emitter, failure]
    end

    draw.()
    {:raw, ref, _} = Process.get(key)
    bytes = :binary.list_to_bin(Enum.to_list(0..255))
    Process.put(key, {:raw, ref, bytes})
    hex = Base.encode16(bytes, case: :lower)
    ids = for _ <- 1..4, id <- draw.(), do: id |> String.split("_") |> List.last()
    assert Enum.join(ids) == hex
    assert Process.get(key) == nil

    # Another binding's batch, then the hex batch that older versions kept.
    for stale <- [{:raw, make_ref(), bytes}, {ref, hex}] do
      Process.put(key, stale)
      draw.()
      assert {:raw, ^ref, rest} = Process.get(key)
      assert byte_size(rest) == 448
    end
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
    stop_supervised!(Lease)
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
    slots = :sys.get_state(a.writer).ingress.slots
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
      pending = :ets.tab2list(slots)
      assert length(pending) == 3
      encoded = :erlang.term_to_binary(pending)
      refute encoded =~ @private
      refute encoded =~ a.user.id
      refute encoded =~ "AccountSettingsLive"
    after
      :sys.resume(a.writer)
    end

    cut = detail(a)

    assert [_, %{"kind" => "db.query", "duration_us" => 20}, %{"phase" => "exception"}] =
             cut.events

    refute Jason.encode!(cut.events) =~ @private
  end

  @tag :capture_invite
  test "queries and the Issues reference survive an exception inside the operation", %{a: a} do
    meta = Map.put(metadata(a), :component, AccountUserFormComponent)
    span = meta.telemetry_span_context
    duration = System.convert_time_unit(60, :second, :native)
    emit([:phoenix, :live_component, :handle_event, :start], %{}, meta)
    query()

    assert_raise RuntimeError, fn ->
      Instrumentation.operation(meta.socket.assigns.current_scope, "members.invite", fn ->
        query()
        raise @private
      end)
    end

    query()
    assert {:ok, tenant, failure} = Collector.Callback.failure_reference(span)
    emit([:phoenix, :live_component, :handle_event, :exception], %{duration: duration}, meta)
    refute inspect(Process.get({Collector.Callback, :exception})) =~ a.user.id
    assert {:ok, ^tenant, ^failure} = Collector.Callback.failure_reference(span)

    cut = detail(a)
    assert failure.trigger_event_id == cut.terminal.event_id
    assert Enum.map(cut.events, & &1["emitter_seq"]) == ~w(1 2 3 4 5)
    refute Jason.encode!(cut.events) =~ @private
    assert %{"status" => "complete", "outcome" => "exception"} = latest_root(a).detail
  end

  @tag :capture_invite
  @tag anchor_offset: -3600
  test "completion is the operation's own UTC while public events keep the boot anchor", %{a: a} do
    ref = make_ref()
    stop = [:goodbase, :operation, :stop]
    :ok = :telemetry.attach(ref, stop, &__MODULE__.forward_duration/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)

    meta = Map.put(metadata(a), :component, AccountUserFormComponent)
    scope = meta.socket.assigns.current_scope
    emit([:phoenix, :live_component, :handle_event, :start], %{}, meta)
    before = DateTime.utc_now()
    assert :ok = Instrumentation.operation(scope, "members.invite", fn -> :ok end)
    later = DateTime.utc_now()
    duration = System.convert_time_unit(60, :second, :native)
    emit([:phoenix, :live_component, :handle_event, :stop], %{duration: duration}, meta)

    assert_received {:operation_duration, native}
    list(a)
    assert %{detail: invite, terminal: terminal} = latest_root(a)
    assert %{"status" => "complete", "completed_at" => at, "duration_us" => us} = invite
    assert OperationDetail.valid?(invite, terminal.duration_us)
    assert us == System.convert_time_unit(native, :native, :microsecond)

    assert {:ok, %DateTime{microsecond: {_, 6}} = completed, 0} = DateTime.from_iso8601(at)
    assert DateTime.compare(completed, before) in [:gt, :eq]
    assert DateTime.compare(completed, later) in [:lt, :eq]

    public = DateTime.from_unix!(a.binding.anchor_us + terminal.mono_us, :microsecond)
    assert terminal.at == DateTime.to_iso8601(public)
  end

  test "component actions resolve under their own module", %{a: a} do
    meta = Map.put(metadata(a), :component, AccountUserFormComponent)
    emit([:phoenix, :live_component, :handle_event, :start], %{}, meta)
    query()
    emit([:phoenix, :live_component, :handle_event, :stop], %{duration: 1}, meta)

    assert %{action: "members.add", kind: "lv.component_event", events: [_, _, _]} =
             detail(a)
  end

  describe "the connected invitation form" do
    setup %{a: a, b: b} do
      own = AuthorizationFixtures.account_scope_fixture(a.user, a.account).account_user
      other = AccountsFixtures.account_user_fixture(a.user, b.account, :admin)
      form = invitation_form(a.conn, a.account)
      handler = {__MODULE__, make_ref()}
      events = for phase <- [:stop, :exception], do: [:goodbase, :operation, phase]
      :ok = :telemetry.attach_many(handler, events, &__MODULE__.forward/4, {self(), [own, other]})
      on_exit(fn -> :telemetry.detach(handler) end)
      %{form: form}
    end

    test "one user's saves in two accounts each belong to that account alone",
         %{a: a, b: b} = c do
      other_form = invitation_form(a.conn, b.account)

      render_submit(c.form, %{"email" => "first@example.com"})

      assert_received {:operation, :stop, %{name: "members.invite", outcome: :success},
                       [true, false]}

      refute_received {:operation, _, _, _}
      assert %{action: "members.add", terminal: %{phase: "stop"}} = left = detail(a)
      assert list(b) == []

      render_submit(other_form, %{"email" => "second@example.com"})

      assert_received {:operation, :stop, %{name: "members.invite", outcome: :success},
                       [false, true]}

      refute_received {:operation, _, _, _}
      assert %{action: "members.add", terminal: %{phase: "stop"}} = right = detail(b)
      assert detail(a).root_id == left.root_id
      refute left.root_id == right.root_id
      assert {:error, :not_found} = EventBuffer.get(a.writer, a.get, right.observation_id)
      assert {:error, :not_found} = EventBuffer.get(b.writer, b.get, left.observation_id)

      assert member?(a.account, "first@example.com")
      refute member?(a.account, "second@example.com")
      assert member?(b.account, "second@example.com")
      refute member?(b.account, "first@example.com")
    end

    test "admits save as the operator action and leaves validate unnamed", %{a: a, b: b} = c do
      render_change(c.form, %{"email" => "draft@example.com"})
      assert %{action: nil, kind: "lv.component_event"} = detail(a)
      refute_received {:operation, _, _, _}

      render_submit(c.form, %{"email" => "invited@example.com"})

      assert_received {:operation, :stop, %{name: "members.invite", outcome: :success},
                       [true, false]}

      refute_received {:operation, _, _, _}

      assert [row] = Enum.filter(list(a), &(&1.action == "members.add"))
      assert {:ok, cut} = EventBuffer.get(a.writer, a.get, row.observation_id)
      assert %{phase: "stop"} = cut.terminal
      assert Enum.any?(cut.events, &(&1["kind"] == "db.query"))
      refute Jason.encode!(cut.events) =~ "invited@example.com"
      assert length(list(a)) == 2
      assert list(b) == []
    end

    test "a rejected address is still one admitted save", %{a: a} = c do
      assert render_submit(c.form, %{"email" => "invalid"}) =~ "must have the @ sign"

      assert_received {:operation, :stop, %{name: "members.invite", outcome: :invalid},
                       [true, false]}

      refute_received {:operation, _, _, _}
      assert %{action: "members.add", terminal: %{phase: "stop"}} = detail(a)
    end

    test "an impersonated save runs the operation but is not admitted", %{a: a} do
      operator = AccountsFixtures.superadmin_fixture()
      conn = log_in_user(build_conn(), operator)
      session = conn |> Plug.Conn.get_session(:user_token) |> Accounts.session_token_id()
      opts = [session_token_id: session]
      {:ok, _} = Impersonation.start(Scope.for_user(operator), a.user.id, opts)

      conn
      |> invitation_form(a.account)
      |> render_submit(%{"email" => "impersonated@example.com"})

      assert_received {:operation, :stop,
                       %{name: "members.invite", outcome: :success, impersonating?: true},
                       [false, false]}

      refute_received {:operation, _, _, _}
      assert member?(a.account, "impersonated@example.com")
      assert list(a) == []
    end

    test "an unconfirmed member's save succeeds but is admitted only once confirmed", %{a: a} do
      user = AccountsFixtures.unconfirmed_user_fixture()
      AccountsFixtures.account_user_fixture(user, a.account, :admin)

      build_conn()
      |> log_in_user(user)
      |> invitation_form(a.account)
      |> render_submit(%{"email" => "unconfirmed@example.com"})

      assert_received {:operation, :stop, %{name: "members.invite", outcome: :success}, _}
      assert member?(a.account, "unconfirmed@example.com")
      assert list(a) == []

      {token, _} = AccountsFixtures.generate_user_magic_link_token(user)
      {:ok, {confirmed, _}} = Accounts.login_user_by_magic_link(token)

      build_conn()
      |> log_in_user(confirmed)
      |> invitation_form(a.account)
      |> render_submit(%{"email" => "confirmed@example.com"})

      assert_received {:operation, :stop, %{name: "members.invite", outcome: :success}, _}
      assert member?(a.account, "confirmed@example.com")
      assert %{action: "members.add", terminal: %{phase: "stop"}} = detail(a)
    end

    @tag :capture_invite
    test "an opted-in account keeps the operation beside its save", %{a: a, b: b} = c do
      for {email, outcome} <- [{"invalid", "invalid"}, {"kept@example.com", "success"}] do
        render_submit(c.form, %{"email" => email})

        assert_received {:operation, :stop, %{name: "members.invite", outcome: actual},
                         [true, false]}

        assert Atom.to_string(actual) == outcome
        list(a)
        cut = latest_root(a)
        assert %{phase: "stop", duration_us: duration} = cut.terminal
        assert OperationDetail.valid?(cut.detail, duration)

        build = Instrumentation.build_id()
        assert %{"status" => "complete", "build_id" => ^build, "outcome" => ^outcome} = cut.detail
      end

      for row <- list(a) do
        assert {:ok, detail} = EventBuffer.get(a.writer, a.get, row.observation_id)
        refute Map.has_key?(detail, :detail)
        ranks = Enum.map(detail.events, &String.to_integer(&1["emitter_seq"]))
        assert Enum.sort(ranks) == Enum.to_list(1..length(ranks))
        refute Jason.encode!(detail.events) =~ "members.invite\""
      end

      other = invitation_form(a.conn, b.account)
      render_submit(other, %{"email" => "other@example.com"})
      list(b)
      assert %{detail: nil, terminal: %{phase: "stop"}} = latest_root(b)
    end

    test "a direct context call is one operation and no callback", %{a: a} do
      scope = AuthorizationFixtures.account_scope_fixture(a.user, a.account)
      assert {:ok, _} = Accounts.invite_user_to_account(scope, "direct@example.com", [])

      assert_received {:operation, :stop, %{name: "members.invite", outcome: :success},
                       [true, false]}

      refute_received {:operation, _, _, _}
      assert list(a) == []
    end
  end

  defp invitation_form(conn, account) do
    {:ok, view, _} = live(conn, "/dashboard/accounts/#{account.slug}/users/new")
    element(view, "#account-user-form")
  end

  defp latest_root(tenant) do
    state = :sys.get_state(tenant.writer)
    roots = state.rings[state.accounts[tenant.account.id]].roots
    roots |> Map.values() |> Enum.max_by(& &1.start_us)
  end

  defp member?(account, email) do
    Enum.any?(Accounts.list_account_members(account.id), &(&1.user.email == email))
  end

  def forward([_, _, phase], _, metadata, {pid, memberships}) do
    matches =
      for m <- memberships do
        Instrumentation.current_scope_matches?(
          metadata.operation_id,
          m.account_id,
          m.user_id,
          m.id
        )
      end

    send(pid, {:operation, phase, metadata, matches})
  end

  def forward_duration(_, %{duration: duration}, %{name: "members.invite"}, pid),
    do: send(pid, {:operation_duration, duration})

  def forward_duration(_, _, _, _), do: :ok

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

    assert {:ok, %{observations: [], losses: %{ingress_busy: 2}}} =
             EventBuffer.list(a.writer, a.list)

    assert {:ok, %{losses: losses}} = EventBuffer.list(b.writer, b.list)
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

    assert {:ok, %{observations: [], losses: %{handler_down: 1}}} =
             EventBuffer.list(a.writer, a.list)

    SettingsSave.save(a)
    assert detail(a).action == "a.save"
  end

  test "lease loss cancels in-flight work and detaches for every account", %{a: a, b: b} do
    meta = metadata(a)
    emit(@start, %{}, meta)
    stop_supervised!(Lease)
    query()
    emit(@stop, %{duration: 1}, meta)
    assert %{mode: :detached} = Collector.status()

    for tenant <- [a, b] do
      SettingsSave.save(tenant)
      assert {:error, :not_found} = EventBuffer.list(tenant.writer, tenant.list)
    end

    for name <- [@query, @start, @stop] do
      refute Enum.any?(:telemetry.list_handlers(name), &(&1.id == Collector))
    end
  end
end
