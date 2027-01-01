defmodule GoodBase.Runtime.Production.InviteCaptureTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GoodBase.{Accounts, AccountsFixtures, Instrumentation, Repo, TestEnv}
  alias GoodBase.Runtime.Fixtures

  alias GoodBase.Runtime.Production.{
    EventBuffer,
    IncidentService,
    Links,
    OperationDetail,
    Policy,
    TenantGrant
  }

  alias GoodBase.Runtime.Production.Storage.Incident

  @callback_event [:phoenix, :live_component, :handle_event]
  @recorded [[:goodbase, :repo, :query]] ++
              for(
                source <- [@callback_event, [:goodbase, :operation]],
                phase <- [:start, :stop, :exception],
                do: source ++ [phase]
              )

  defmodule Work do
    # The work runs in the LiveView process, so the test hands it over through config.
    def assign(place, fun),
      do: TestEnv.put_env_on_exit(:goodbase_runtime, __MODULE__, {place, fun})

    def run(place) do
      case Application.get_env(:goodbase_runtime, __MODULE__) do
        {^place, fun} -> fun.()
        _ -> :ok
      end
    end
  end

  defmodule InsideMembership do
    use GoodBase.Accounts.Lifecycle

    def before_invite_member(_, _, _) do
      Work.run(:inside)
      :ok
    end
  end

  defmodule AfterMembership do
    use Swoosh.Adapter

    def deliver(_, _) do
      Work.run(:after)
      {:ok, %{}}
    end
  end

  setup :register_and_log_in_user

  setup %{user: user} = tags do
    account = AccountsFixtures.account_fixture()
    AccountsFixtures.account_user_fixture(user, account, :admin)
    {fixture, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    now = DateTime.utc_now()
    aliases = %{{"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add"}

    rules = %{
      slow: %{id: "slow", kind: :slow_liveview, action: "members.add", threshold_ms: 250},
      failed: %{id: "failed", kind: :liveview_exception, action: "members.add", link: :existing}
    }

    config = %{
      id: account.id,
      aliases: aliases,
      capture_units: ["members.add"],
      rules: for({tag, rule} <- rules, tags[tag], do: rule)
    }

    {:ok, policy} =
      Policy.parse(
        Keyword.merge(fixture.policy, accounts: [config], deployment: Ecto.UUID.generate())
      )

    boot = fixture.trigger.runtime_id
    issues = if tags[:issues], do: start_issues()
    links = if issues, do: [sink: issues.sink], else: []

    %{pin: pin, buffer: buffer, service: service} =
      Fixtures.start_production!(
        policy,
        [runtime_id: boot, release_id: "operator-release"] ++ links
      )

    until = DateTime.add(now, 600)

    principal = %{
      hd(fixture.principals)
      | account_id: account.id,
        expires_at: until,
        window: %{issued_at: DateTime.add(now, -60), until: until}
    }

    grant = fn operation, runtime ->
      request =
        TenantGrant.bind(
          %{
            deployment: pin.deployment,
            operation: operation,
            reason: :verification,
            runtime_id: runtime
          },
          principal
        )

      {:ok, grant} = TenantGrant.read(policy, pin, request, principal, now)
      grant
    end

    %{
      account: account,
      buffer: buffer,
      service: service,
      issues: issues,
      tenant: %{deployment: pin.deployment, account_id: account.id},
      list: grant.(:observations, boot),
      get: grant.(:incident, nil)
    }
  end

  test "recording a real save without a matching rule creates no incident", c do
    save(c)
    :sys.get_state(c.service)
    assert Repo.all(Incident) == []
  end

  @tag slow: true
  test "a slow connected save seals one private summary and keeps the legacy response clean", c do
    build = Instrumentation.build_id()
    assert OperationDetail.build?(build)
    {row, incident} = seal_slow_save(c)

    assert %{"status" => "complete", "build_id" => ^build, "outcome" => "success"} =
             detail = incident.evidence["operation"]

    assert OperationDetail.valid?(detail, row.terminal.duration_us)
    assert row.terminal.duration_us - detail["duration_us"] >= 250_000
  end

  @tag slow: true, unverified_build: true
  test "a slow connected save from an unlabeled build seals no operation detail", c do
    refute OperationDetail.build?(Instrumentation.build_id())
    {_row, incident} = seal_slow_save(c)
    assert incident.evidence["operation"] == %{"status" => "incomplete"}
  end

  describe "work on either side of the membership boundary" do
    setup do
      hooks = Application.get_env(:goodbase, :extra_lifecycle_hooks, [])
      mailer = Application.fetch_env!(:goodbase, GoodBase.Mailer)

      TestEnv.put_env_on_exit(
        :goodbase,
        :extra_lifecycle_hooks,
        Keyword.put(hooks, :invite_capture, InsideMembership)
      )

      TestEnv.put_env_on_exit(
        :goodbase,
        GoodBase.Mailer,
        Keyword.put(mailer, :adapter, AfterMembership)
      )
    end

    for place <- [:inside, :after] do
      @tag slow: true, place: place
      test "a slow query #{place} membership is timed on its own side and counted once", c do
        Work.assign(c.place, fn -> Repo.query!("SELECT pg_sleep(0.3)") end)
        record()
        row = save(c)
        incident = sealed(c, row)
        assert member?(c)

        assert %{"outcome" => "success"} = invite = measured(incident, row, :stop, c.place)

        if c.place == :inside,
          do: assert(invite["duration_us"] >= 300_000),
          else: assert(row.terminal.duration_us - invite["duration_us"] >= 300_000)

        assert incident.evidence["db"]["query_time_us"] in 300_000..row.terminal.duration_us
      end

      @tag failed: true, place: place, capture_log: true
      test "an exception #{place} membership keeps the invitation's own outcome", c do
        Work.assign(c.place, fn ->
          Repo.query!("SELECT pg_sleep(0.01)")
          raise "private failure"
        end)

        record()
        row = crash(c)
        incident = sealed(c, row)

        assert %{"outcome" => outcome} = measured(incident, row, :exception, c.place)
        assert {outcome, member?(c)} == expected(c.place)
        refute Jason.encode!(incident.evidence) =~ "private failure"
      end
    end

    if Code.ensure_loaded?(Module.concat(["GoodBase", "Issues", "IncidentLinkFixture"])) do
      for place <- [:inside, :after] do
        @tag failed: true, issues: true, place: place, capture_log: true
        test "an exception #{place} membership links only its own Issues occurrence", c do
          :sys.suspend(c.service)
          Work.assign(c.place, fn -> raise "first failure" end)
          row = crash(c)
          :ok = c.issues.flush.()
          assert [occurrence] = c.issues.ids.(c.account.id)

          # Within the rule's cooldown this is another Issues occurrence but no second incident.
          Work.assign(c.place, fn -> raise "second failure" end)
          crash(c, "second@example.com")
          :ok = c.issues.flush.()
          assert [_, _] = c.issues.ids.(c.account.id)
          :sys.resume(c.service)

          incident = sealed(c, row)
          assert {:linked, ^occurrence} = await_link(c, incident.id, 200)
          assert :ok = Links.reverse_lookup(c.tenant, occurrence)
          assert incident.evidence["operation"]["outcome"] == elem(expected(c.place), 0)

          assert {:ok, reply} = IncidentService.read(c.service, c.get, %{"id" => incident.id})

          assert reply.data["attachment"] == %{
                   "state" => "linked",
                   "occurrence_id" => occurrence
                 }
        end
      end

      @tag failed: true, issues: true, capture_log: true
      test "a failure Issues recorded twice stays unmatched and keeps the invite outcome", c do
        ref = make_ref()
        :ok = :telemetry.attach(ref, @callback_event ++ [:exception], c.issues.capture, %{})
        on_exit(fn -> :telemetry.detach(ref) end)
        :sys.suspend(c.service)
        Work.assign(:after, fn -> raise "private failure" end)
        row = crash(c)
        :ok = c.issues.flush.()
        assert [_, _] = c.issues.ids.(c.account.id)
        :sys.resume(c.service)

        incident = sealed(c, row)
        assert :unmatched = await_link(c, incident.id, 200)
        assert incident.evidence["operation"]["outcome"] == "success"
      end

      defp await_link(c, id, attempts) do
        case Links.status(c.tenant, id) do
          :pending when attempts > 0 ->
            Process.sleep(10)
            await_link(c, id, attempts - 1)

          result ->
            result
        end
      end
    end
  end

  defp expected(:inside), do: {"exception", false}
  defp expected(:after), do: {"success", true}

  defp member?(c) do
    user = Accounts.get_user_by_email("private@example.com")
    user != nil and Accounts.get_account_user(user, c.account) != nil
  end

  # Resolved at runtime because Issues is optional.
  defp start_issues do
    fixture = Module.concat(["GoodBase", "Issues", "IncidentLinkFixture"])
    capture = Module.concat(["GoodBase", "Issues", "TelemetryCapture"])
    writer = Module.concat(["GoodBase", "Issues", "LocalWriter"])
    local = fixture.local()
    start_supervised!({capture, attach_logger: false})

    Map.merge(local, %{
      flush: Function.capture(writer, :flush, 0),
      capture: Function.capture(capture, :handle_event, 4)
    })
  end

  defp record do
    ref = make_ref()
    :ok = :telemetry.attach_many(ref, @recorded, &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)
  end

  # Forwards only what the process running the save emits, from callback start to terminal.
  def forward(event, measurements, metadata, test) do
    if event == @callback_event ++ [:start], do: Process.put(__MODULE__, true)

    if Process.get(__MODULE__),
      do: send(test, {:recorded, event, measurements, metadata[:query]})

    if event in [@callback_event ++ [:stop], @callback_event ++ [:exception]],
      do: Process.delete(__MODULE__)
  end

  # Compares the sealed evidence with the source events of the one recorded save.
  defp measured(incident, row, phase, place) do
    events = recorded()
    assert {@callback_event ++ [^phase], %{duration: callback}, _} = List.last(events)

    {_, [_ | rest]} = Enum.split_while(events, &(not match?({[_, :operation, :start], _, _}, &1)))

    {inside, [{[_, :operation, _], %{duration: duration}, _} | later]} =
      Enum.split_while(rest, &(not match?({[_, :operation, _], _, _}, &1)))

    refute Enum.any?(later, &match?({[_, :operation, _], _, _}, &1))

    slow = fn list ->
      Enum.count(list, fn {_, _, sql} -> is_binary(sql) and sql =~ "pg_sleep" end)
    end

    assert {slow.(inside), slow.(later)} == if(place == :inside, do: {1, 0}, else: {0, 1})

    invite = incident.evidence["operation"]
    assert %{"status" => "complete"} = invite
    assert OperationDetail.valid?(invite, row.terminal.duration_us)
    assert row.terminal.phase == Atom.to_string(phase)
    assert row.terminal.duration_us == us(callback)
    assert incident.evidence["duration_us"] == us(callback)
    assert invite["duration_us"] == us(duration)

    times = for {[_, :repo, :query], timing, _} <- events, do: us(timing.query_time)
    db = incident.evidence["db"]
    assert db["observed_queries"] == length(times)
    assert db["timed_queries"] == length(times)
    assert db["query_time_us"] == Enum.sum(times)
    invite
  end

  defp recorded do
    receive do
      {:recorded, event, measurements, sql} -> [{event, measurements, sql} | recorded()]
    after
      0 -> []
    end
  end

  defp us(native), do: System.convert_time_unit(native, :native, :microsecond)

  # Core starts its monotonic timer after dispatching start to subscribers.
  def delay(_, _, %{name: "members.invite"}, _), do: Process.sleep(260)
  def delay(_, _, _, _), do: :ok

  defp seal_slow_save(c) do
    ref = make_ref()
    :ok = :telemetry.attach(ref, [:goodbase, :operation, :start], &__MODULE__.delay/4, nil)
    on_exit(fn -> :telemetry.detach(ref) end)
    row = save(c)
    {row, sealed(c, row)}
  end

  defp sealed(c, row) do
    :sys.get_state(c.service)

    assert [%Incident{state: :sealed, release_id: "operator-release"} = incident] =
             Repo.all(Incident)

    assert incident.observation_id == row.observation_id
    assert incident.evidence["revision"] == row.revision
    assert is_integer(incident.evidence["db"]["observed_queries"])
    assert incident.evidence["db"]["observed_queries"] > 0
    assert incident.projection == "prod-operation-v1"

    assert {:ok, reply} = IncidentService.read(c.service, c.get, %{"id" => incident.id})
    assert reply.data["duration_us"] == row.terminal.duration_us

    for private <- ["\"invite\"", "completed_at", "build_id", "private@example.com"] do
      refute Jason.encode!(reply) =~ private
    end

    incident
  end

  defp save(c) do
    {:ok, view, _} = live(c.conn, "/dashboard/accounts/#{c.account.slug}/users/new")
    render_submit(element(view, "#account-user-form"), %{"email" => "private@example.com"})
    assert [row] = observations(c)
    row
  end

  defp crash(c, email \\ "private@example.com") do
    Process.flag(:trap_exit, true)
    earlier = observations(c)
    {:ok, view, _} = live(c.conn, "/dashboard/accounts/#{c.account.slug}/users/new")
    form = element(view, "#account-user-form")
    assert {{%RuntimeError{}, _}, _} = catch_exit(render_submit(form, %{"email" => email}))
    assert [row] = observations(c) -- earlier
    row
  end

  defp observations(c) do
    assert {:ok, %{observations: rows}} = EventBuffer.list(c.buffer, c.list)

    for row <- rows do
      assert row.action == "members.add"
      refute Map.has_key?(row, :detail)
      refute Map.has_key?(row.terminal, :detail)
    end

    rows
  end
end
