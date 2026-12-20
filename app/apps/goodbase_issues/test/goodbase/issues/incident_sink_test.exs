defmodule GoodBase.Issues.IncidentSinkTest do
  use GoodBase.DataCase, async: false

  import GoodBase.TestEnv, only: [put_env_on_exit: 3]

  alias GoodBase.Issues.{
    Error,
    IncidentSink,
    LocalWriter,
    Occurrence,
    Retention,
    TelemetryCapture
  }

  @tenant %{deployment: "shop-prod", account_id: "00000000-0000-4000-8000-000000000002"}
  @other %{@tenant | account_id: "00000000-0000-4000-8000-000000000001"}
  @failure %{
    runtime_id: "ri_00000000000000000000000000000002",
    epoch: "ep_00000000000000000000000000000001",
    root_id: "root_00000000000000000000000000000001",
    trigger_event_id: "ev_00000000000000000000000000000008"
  }
  @incident %{
    incident_id: "inc_00000000000000000000000000000001",
    rule_id: "failure-v1",
    triggered_at: ~U[2026-12-13 15:00:01.940000Z],
    target: {:existing, @failure}
  }
  @slow %{@incident | target: {:local_performance, "save"}, rule_id: "save-v1"}
  @event [:phoenix, :live_view, :handle_event, :exception]

  defmodule Provider do
    def available?(_tenant), do: true
    def failure_reference(span), do: Process.get({__MODULE__, span})
  end

  setup do
    put_env_on_exit(:goodbase_issues, :local_enabled, true)
    put_env_on_exit(:goodbase_issues, :trusted_failure_provider, Provider)
    start_supervised!(LocalWriter)
    start_supervised!({TelemetryCapture, attach_logger: false})

    span = make_ref()
    Process.put({Provider, span}, {:ok, @tenant, @failure})
    %{span: span}
  end

  test "the same span resolves before or after the Issues handler, even in a shared group", %{
    span: span
  } do
    assert [:existing, :local_performance] = IncidentSink.capabilities(@tenant)
    assert {:ok, @tenant, @failure} = Provider.failure_reference(span)
    assert :pending = attach(@tenant, @incident)
    capture(span)
    original = Repo.one!(Occurrence)
    capture(make_ref())
    capture(make_ref(), @other.account_id)
    assert Repo.one!(Error).occurrence_count == 3

    assert {:linked, id} = attach(@tenant, @incident)
    assert id == original.id
    assert {:linked, ^id} = attach(@tenant, @incident)
    assert :unmatched = attach(@tenant, %{@incident | incident_id: Ecto.UUID.generate()})
    assert original == Repo.get!(Occurrence, id)
    assert :ok = IncidentSink.reverse_lookup(@tenant, id)
    assert {:linked, ^id} = IncidentSink.status(@tenant, @incident.incident_id, id)

    other_span = make_ref()
    failure = %{@failure | trigger_event_id: "ev_00000000000000000000000000000009"}
    Process.put({Provider, other_span}, {:ok, @tenant, failure})
    capture(other_span)
    assert {:ok, @tenant, ^failure} = Provider.failure_reference(other_span)
    incident = %{@incident | incident_id: Ecto.UUID.generate(), target: {:existing, failure}}
    assert {:linked, other_id} = attach(@tenant, incident)
    assert id != other_id
    first = @incident.incident_id
    second = incident.incident_id
    pairs = [{first, id}, {second, other_id}]

    assert %{^first => {:linked, ^id}, ^second => {:linked, ^other_id}} =
             IncidentSink.statuses(@tenant, pairs)

    assert %{^first => :removed, ^second => :removed} =
             IncidentSink.statuses(@tenant, [{first, other_id}, {second, id}])

    assert %{^first => :removed, ^second => :removed} = IncidentSink.statuses(@other, pairs)
    assert :removed = IncidentSink.status(@tenant, incident.incident_id, id)
    assert Repo.aggregate(Occurrence, :count) == 4

    Repo.delete!(original)
    assert :removed = IncidentSink.status(@tenant, @incident.incident_id, id)
    assert :removed = attach(@tenant, @incident)
    assert :not_found = IncidentSink.reverse_lookup(@tenant, id)
  end

  test "no matching by group, time, client metadata or partial failure identity", %{span: span} do
    capture(span, nil)
    capture(span, @other.account_id)
    capture("untrusted")
    capture(make_ref())
    assert :pending = attach(@tenant, @incident)
    capture(span)

    for tenant <- [@other, %{@tenant | deployment: "other"}] do
      assert :pending = attach(tenant, @incident)
    end

    for {field, value} <- @failure do
      changed = Map.put(@failure, field, binary_part(value, 0, byte_size(value) - 1) <> "f")
      assert :pending = attach(@tenant, %{@incident | target: {:existing, changed}})
    end

    capture(span)
    assert :unmatched = attach(@tenant, @incident)
    assert Repo.aggregate(Occurrence, :count) == 6
  end

  test "expired mappings are ignored and the deployment bound drops only the mapping", %{
    span: span
  } do
    capture(span)
    Repo.query!("UPDATE issues_failure_refs SET expires_at = clock_timestamp()")
    assert :pending = attach(@tenant, @incident)

    Repo.query!(
      """
      INSERT INTO issues_failure_refs (deployment, account_id, failure_key)
      SELECT $1, $2, int4send(n) FROM generate_series(1, 1000) AS n
      """,
      [@tenant.deployment, Ecto.UUID.dump!(@other.account_id)]
    )

    capture(span)
    assert :pending = attach(@tenant, @incident)
    assert Repo.aggregate(Occurrence, :count) == 2
    assert Repo.query!("SELECT count(*) FROM issues_failure_refs").rows == [[1000]]
  end

  test "missing migration cannot abort an ordinary local write", %{span: span} do
    Repo.query!("ALTER TABLE issues_failure_refs RENAME TO hidden_failure_refs")
    assert :unavailable = IncidentSink.capabilities(@tenant)
    assert :unavailable = attach(@tenant, @incident)
    capture(span)
    assert Repo.one!(Error).occurrence_count == 1
    assert Repo.one!(Occurrence).account_id == @tenant.account_id
  end

  test "missing provider disables only existing links and stopped writer disables both", %{
    span: span
  } do
    put_env_on_exit(:goodbase_issues, :trusted_failure_provider, nil)
    capture(span)
    assert [:local_performance] = IncidentSink.capabilities(@tenant)
    assert :unavailable = attach(@tenant, @incident)
    assert {:linked, id} = attach(@tenant, @slow)
    stop_supervised!(LocalWriter)
    assert :unavailable = IncidentSink.capabilities(@tenant)
    assert :unavailable = attach(@tenant, @slow)
    assert :unavailable = IncidentSink.status(@tenant, @slow.incident_id, id)
    assert :unavailable = IncidentSink.reverse_lookup(@tenant, id)
  end

  test "malformed attachments are refused without writes" do
    for request <- [
          Map.put(@slow, :payload, "secret"),
          %{@slow | target: {:local_performance, "unsafe action"}},
          %{@slow | rule_id: String.duplicate("a", 97)},
          %{@slow | triggered_at: nil},
          %{@incident | target: {:existing, Map.put(@failure, :payload, "secret")}}
        ] do
      assert :failed = attach(@tenant, request)
    end

    refute Repo.exists?(Error)
  end

  test "retention reclaims expired private rows without touching the original occurrence", %{
    span: span
  } do
    capture(span)
    assert {:linked, id} = attach(@tenant, @incident)
    Repo.query!("UPDATE issues_failure_refs SET expires_at = clock_timestamp()")
    Repo.query!("UPDATE issues_incident_receipts SET expires_at = clock_timestamp()")
    assert :not_found = IncidentSink.reverse_lookup(@tenant, id)
    Retention.run()
    assert Repo.get!(Occurrence, id)
    assert Repo.query!("SELECT count(*) FROM issues_failure_refs").rows == [[0]]
    assert Repo.query!("SELECT count(*) FROM issues_incident_receipts").rows == [[0]]
  end

  test "caller rollback, retry, removal and exact tenant checks for local performance" do
    assert :failed = IncidentSink.attach(@tenant, @slow)

    assert {:error, :abort} =
             Repo.transaction(fn ->
               assert {:linked, _} = IncidentSink.attach(@tenant, @slow)
               Repo.rollback(:abort)
             end)

    refute Repo.exists?(Error)
    assert {:linked, id} = attach(@tenant, @slow)
    assert {:linked, ^id} = attach(@tenant, @slow)
    assert :unmatched = attach(@tenant, %{@slow | target: {:local_performance, "other"}})

    assert %Error{source: "server", kind: "RuntimeSlowLiveView", occurrence_count: 1} =
             error = Repo.one!(Error)

    assert byte_size(error.fingerprint) == 64
    occurrence = Repo.one!(Occurrence)
    assert occurrence.inserted_at == @slow.triggered_at
    assert occurrence.account_id == @tenant.account_id
    assert occurrence.context == %{}
    assert occurrence.breadcrumbs == []
    assert occurrence.stacktrace == %{"lines" => []}

    for tenant <- [@other, %{@tenant | deployment: "other"}] do
      assert :not_found = IncidentSink.reverse_lookup(tenant, id)
      assert :removed = IncidentSink.status(tenant, @slow.incident_id, id)
    end

    Repo.delete!(occurrence)
    assert :removed = attach(@tenant, @slow)
    refute Repo.exists?(Occurrence)
    assert Repo.one!(Error).occurrence_count == 1
  end

  test "grouping includes deployment, account, action and rule and preserves mute" do
    assert {:linked, _} = attach(@tenant, @slow)
    error = Repo.one!(Error)
    Repo.update!(change(error, status: "resolved", muted: true))

    for {tenant, request} <- [
          {@tenant, @slow},
          {@other, @slow},
          {%{@tenant | deployment: "other"}, @slow},
          {@tenant, %{@slow | rule_id: "other"}},
          {@tenant, %{@slow | target: {:local_performance, "other"}}}
        ] do
      assert {:linked, _} = attach(tenant, %{request | incident_id: Ecto.UUID.generate()})
    end

    assert Repo.aggregate(Error, :count) == 5

    assert %Error{status: "resolved", muted: true, occurrence_count: 2} =
             Repo.get!(Error, error.id)
  end

  test "private references never reach the local event, group, logs or cloud", %{span: span} do
    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(owner, {:cloud, Jason.decode!(body)})
      Req.Test.json(conn, %{"data" => %{"id" => "test"}})
    end)

    for {key, value} <- [
          cloud_enabled: true,
          async: false,
          api_url: "https://goodissues.test",
          api_key: "test",
          project_id: "test",
          req_options: [plug: {Req.Test, __MODULE__}]
        ] do
      put_env_on_exit(:goodbase_issues, key, value)
    end

    put_env_on_exit(:goodbase_issues, :trusted_failure_provider, nil)
    capture(span)
    assert_receive {:cloud, payload}
    Application.put_env(:goodbase_issues, :trusted_failure_provider, Provider)

    logs =
      ExUnit.CaptureLog.capture_log(fn ->
        capture(span)
        assert {:linked, _} = attach(@tenant, @incident)
        assert {:linked, _} = attach(@tenant, %{@slow | incident_id: Ecto.UUID.generate()})
      end)

    assert_receive {:cloud, ^payload}
    refute_received {:cloud, _}

    for value <- Map.values(@failure) ++ [@incident.incident_id, @tenant.deployment] do
      refute inspect({payload, Repo.all(Error), Repo.all(Occurrence), logs}, limit: :infinity) =~
               value
    end
  end

  defp capture(span, account_id \\ @tenant.account_id) do
    :telemetry.execute(@event, %{}, %{
      kind: :error,
      reason: RuntimeError.exception("test"),
      stacktrace: [],
      telemetry_span_context: span,
      failure: @failure,
      socket: %{view: ExampleView, assigns: %{current_account: %{id: account_id}}}
    })

    assert :ok = LocalWriter.flush()
  end

  defp attach(tenant, request) do
    {:ok, result} = Repo.transaction(fn -> IncidentSink.attach(tenant, request) end)
    result
  end
end
