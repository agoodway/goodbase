defmodule GoodBase.Runtime.Production.AuditTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]
  import Plug.Conn
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, RateLimit, Repo}
  alias GoodBase.Accounts.User
  alias GoodBase.Runtime.Production.Access.Gate
  alias GoodBase.Runtime.Production.{Audit, Fields, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.Audit.{Admission, Ingress, Maintenance, Store}
  alias GoodBase.Runtime.Production.Storage.AccessEvent
  alias GoodBase.Runtime.ProductionReader
  alias GoodBaseWeb.Plugs.ApiAuth
  alias GoodBaseWeb.Plugs.RateLimit, as: RateLimitPlug

  setup_all do
    {scenario, []} =
      Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)

    {:ok, policy} = Policy.parse(scenario.policy)

    {:ok, grant} =
      TenantGrant.capture(policy, Policy.pin(policy), scenario.trigger, %{
        account_id: scenario.trigger.account_id,
        active: true
      })

    %{scenario: scenario, grant: grant, id: scenario.incident.id}
  end

  setup do
    :ok = Sandbox.checkout(Repo)
    :ok
  end

  defp rows, do: Repo.all(from(e in AccessEvent, order_by: e.at))

  defp ingress(operation \\ :nodes) do
    Plug.Test.conn(:get, "/?secret=canary")
    |> Phoenix.Controller.put_format("json")
    |> put_req_header("x-request-id", "canary")
    |> put_req_header("user-agent", "canary")
    |> Ingress.call(operation)
  end

  defp minimal(event) do
    assert Fields.id?(event.request_id, "req_")
    assert %DateTime{} = event.at

    for key <-
          AccessEvent.__schema__(:fields) -- [:at, :request_id, :operation, :disposition, :reason] do
      assert is_nil(Map.fetch!(event, key))
    end
  end

  test "real authentication halt leaves only a generated attempt and denial" do
    conn = ingress(:incident)
    assert [attempt] = rows()
    assert attempt.disposition == :attempt
    assert %{halted: true, status: 401} = ApiAuth.call(conn, :require_api_auth)
    assert [^attempt, denial] = rows()
    assert denial.operation == :incident
    assert denial.reason == :unauthenticated
    assert denial.disposition == :denied
    assert denial.request_id == attempt.request_id
    Enum.each(rows(), &minimal/1)
  end

  test "general API rate limit halt preserves retry-after and commits a minimal denial" do
    previous = Application.get_env(:goodbase, RateLimit)
    on_exit(fn -> Application.put_env(:goodbase, RateLimit, previous) end)
    Application.put_env(:goodbase, RateLimit, enabled: true)
    key = Ecto.UUID.generate()

    opts =
      RateLimitPlug.init(
        bucket: :runtime_audit,
        by: fn _ -> key end,
        scale: 60_000,
        limit: 1,
        format: :json
      )

    refute RateLimitPlug.call(Plug.Test.conn(:get, "/"), opts).halted
    conn = RateLimitPlug.call(ingress(), opts)
    assert conn.halted and conn.status == 429
    assert [_] = get_resp_header(conn, "retry-after")
    assert [attempt, %{reason: :rate_limited} = denial] = rows()
    assert attempt.request_id == denial.request_id
    minimal(denial)
  end

  test "pre-controller outcomes and accidental successful replies cannot bypass admission" do
    for {status, reason} <- [
          {400, :invalid_request},
          {403, :forbidden},
          {404, :not_found},
          {409, :incompatible_version},
          {504, :deadline}
        ] do
      conn = send_resp(ingress(), status, "")
      assert conn.status == status
      assert List.last(rows()).reason == reason
    end

    assert %{status: 503, resp_body: ""} = send_resp(ingress(), 200, "canary")
    assert List.last(rows()).reason == :store_unavailable
  end

  test "probe and all transition types participate in the enclosing transaction", c do
    assert :ok = Audit.ready()
    assert rows() == []

    assert {:error, :rollback} =
             Repo.transact(fn ->
               assert :ok = Audit.ready()
               assert :ok = Audit.transition(:sealed, c.grant, c.id)
               assert [%{operation: :sealed}] = rows()
               {:error, :rollback}
             end)

    assert rows() == []

    for event <- [
          :reserved,
          :sealed,
          :abandoned,
          :purged,
          {:attachment, :linked},
          {:attachment, :failed}
        ] do
      assert {:ok, :saved} =
               Repo.transact(fn ->
                 :ok = Audit.transition(event, c.grant, c.id)
                 {:ok, :saved}
               end)

      row = List.last(rows())

      assert {row.operation, row.disposition} ==
               if(is_tuple(event), do: event, else: {event, :complete})

      assert row.actor == :system
      assert row.rule_id == c.grant.binding.rule_id
      assert row.account_id == c.grant.binding.account_id
      assert row.incident_id == c.id
      assert row.observation_id == c.grant.binding.observation_id
      assert row.generation == c.grant.policy.generation
    end
  end

  @tag capture_log: true
  test "no standalone, unknown or malformed writes", c do
    assert {:error, :audit_unavailable} = Audit.transition(:sealed, c.grant, c.id)

    for {event, id} <- [{:sealed, "canary"}, {:other, c.id}, {{:attachment, "canary"}, c.id}] do
      assert {:error, :audit_unavailable} =
               Repo.transact(fn -> Audit.transition(event, c.grant, id) end)
    end

    assert rows() == []
  end

  test "policy and aggregate drops are projected with no digest or trigger detail", c do
    pin = c.grant.policy

    assert {:ok, :saved} =
             Repo.transact(fn ->
               :ok = Audit.policy(pin)
               :ok = Audit.drops(c.grant, :cooldown, 12)
               :ok = Audit.policy(%{pin | enabled: false})
               {:ok, :saved}
             end)

    assert [
             %{actor: :system, operation: :policy_activated, account_id: nil},
             %{operation: :drops, count: 12, gap_codes: ["cooldown"], observation_id: nil} = drop,
             %{actor: :system, operation: :policy_disabled, account_id: nil}
           ] = rows()

    assert drop.rule_id == c.grant.binding.rule_id
    assert drop.account_id == c.grant.binding.account_id
  end

  test "physical capacity alerts at 80 percent and fails closed at 1 GiB" do
    assert capture_log(fn -> Store.check_capacity!(858_993_459) end) == ""
    assert capture_log(fn -> Store.check_capacity!(858_993_460) end) =~ "80%"
    assert_raise RuntimeError, fn -> Store.check_capacity!(1_073_741_824) end
  end

  @tag capture_log: true
  test "read commits cannot be nested inside a caller transaction or replayed" do
    ledger = Audit.ledger(:nodes)
    assert {:error, :audit_unavailable} = Repo.transact(fn -> ledger.(:attempt, nil) end)
    assert {:error, :audit_unavailable} = ledger.(:forbidden, nil)
    assert rows() == []
  end

  defp reject(disposition) do
    Repo.query!(
      "ALTER TABLE runtime_access_events ADD CONSTRAINT fail_#{disposition} CHECK (disposition <> '#{disposition}') NOT VALID"
    )
  end

  test "attempt failure blocks ingress, direct dispatch, readiness and transition persistence",
       c do
    reject("attempt")

    assert capture_log(fn ->
             assert %{status: 503, halted: true, resp_body: ""} = ingress()
             assert {:error, :audit_unavailable} = Audit.ready()

             assert {:error, :audit_unavailable} =
                      Gate.read(nil, nil, nil, %{ledger: Audit.ledger(:nodes)}, fn _ ->
                        send(self(), :work)
                      end)

             refute_received :work
             reject("complete")

             assert {:error, :audit_unavailable} =
                      Repo.transact(fn ->
                        Repo.query!("CREATE TEMP TABLE capture_fixture (id text)")
                        Audit.transition(:sealed, c.grant, c.id)
                      end)
           end) =~ "Runtime audit unavailable"

    assert [[nil]] = Repo.query!("SELECT to_regclass('capture_fixture')::text").rows
    assert rows() == []
  end

  test "a ledger without operation examples fails closed for that operation only" do
    Repo.query!(
      "ALTER TABLE runtime_access_events ADD CONSTRAINT old_ledger CHECK (operation <> 'operation_examples') NOT VALID"
    )

    assert capture_log(fn ->
             assert %{status: 503, halted: true} = ingress(:operation_examples)
           end) =~ "Runtime audit unavailable"

    assert :ok = Audit.ready()
    refute ingress(:incidents).halted
    assert [%{operation: :incidents}] = rows()
  end

  test "operation examples keep a resource-free admission denial sample" do
    Admission.init()
    assert :ok = Admission.denied(:operation_examples, 403, true)

    assert [["operation_examples", "forbidden"]] =
             Repo.query!("SELECT operation, reason FROM runtime_ingress_denials").rows

    assert rows() == []
  end

  test "interrupted operation examples are reconciled" do
    Repo.query!(
      """
      INSERT INTO runtime_access_events (request_id, operation, disposition, at)
      VALUES ($1, 'operation_examples', 'attempt',
              (statement_timestamp() AT TIME ZONE 'UTC') - interval '31 seconds')
      """,
      ["req_" <> String.duplicate("1", 32)]
    )

    assert {:ok, 1} = Maintenance.reconcile()
    assert [_, %{operation: :operation_examples, disposition: :interrupted}] = rows()
  end

  test "denial remains denied on terminal failure" do
    reject("denied")

    assert capture_log(fn ->
             assert %{status: 403, resp_body: ""} = send_resp(ingress(), 403, "canary")
           end) =~ "Runtime audit unavailable"

    assert [%{disposition: :attempt}] = rows()
  end

  test "only attempts outstanding for at least 30 seconds are reconciled once" do
    [a, b, d] =
      for n <- 1..3 do
        id = "req_" <> String.pad_leading(to_string(n), 32, "0")

        Repo.query!(
          """
          INSERT INTO runtime_access_events (request_id, operation, disposition, at)
          VALUES ($1, 'nodes', 'attempt', (statement_timestamp() AT TIME ZONE 'UTC') - interval '31 seconds')
          """,
          [id]
        )

        id
      end

    Repo.query!(
      """
      INSERT INTO runtime_access_events (request_id, operation, disposition, reason)
      VALUES ($1, 'nodes', 'denied', 'forbidden')
      """,
      [d]
    )

    ingress()
    assert {:ok, 2} = Maintenance.reconcile()
    assert {:ok, 0} = Maintenance.reconcile()
    interrupted = Enum.filter(rows(), &(&1.disposition == :interrupted))
    assert Enum.sort(Enum.map(interrupted, & &1.request_id)) == [a, b]
    Enum.each(interrupted, &minimal/1)
  end

  test "reconciliation drains equal-time backlogs across its persistent watermark" do
    Repo.query!("""
    INSERT INTO runtime_access_events (request_id, operation, disposition, at)
    SELECT 'req_' || lpad(n::text, 32, '0'), 'nodes', 'attempt',
           (statement_timestamp() AT TIME ZONE 'UTC') - interval '2 hours'
    FROM generate_series(1, 101) n
    """)

    assert {:ok, 100} = Maintenance.reconcile()
    assert {:ok, 1} = Maintenance.reconcile()
    assert {:ok, 0} = Maintenance.reconcile()

    assert [[101]] =
             Repo.query!(
               "SELECT count(DISTINCT request_id) FROM runtime_access_events WHERE disposition = 'interrupted'"
             ).rows
  end

  @tag capture_log: true
  test "a missing current partition stays closed until explicit maintenance" do
    Repo.query!("""
    DO $test$
    BEGIN
      EXECUTE format('DROP TABLE %I', 'runtime_access_events_' ||
                     to_char(now() AT TIME ZONE 'UTC', 'YYYYMMDD'));
    END
    $test$
    """)

    assert {:error, :audit_unavailable} = Audit.ready()
    assert %{status: 503, halted: true} = ingress()
    refute partition?(0)
    assert :ok = Maintenance.partitions(1)
    assert :ok = Audit.ready()
    assert rows() == []
  end

  test "privileged daily provisioning is repeatable and drops only fully expired UTC days" do
    Repo.query!(
      "SELECT runtime_access_partition((now() AT TIME ZONE 'UTC')::date + n) FROM generate_series(-91,-90) n"
    )

    assert partition?(-91)
    refute partition?(4)
    assert :ok = Maintenance.partitions(4)
    assert :ok = Maintenance.partitions(4)
    refute partition?(-91)
    assert partition?(-90)
    assert Enum.all?(0..4, &partition?/1)
    refute partition?(5)
  end

  defp partition?(n) do
    [[present]] =
      Repo.query!(
        """
        SELECT to_regclass('runtime_access_events_' || to_char((now() AT TIME ZONE 'UTC')::date + $1::int, 'YYYYMMDD')) IS NOT NULL
        """,
        [n]
      ).rows

    present
  end

  describe "through the integrated read gate" do
    setup %{scenario: scenario} do
      {:ok, user} =
        Accounts.register_user(%{email: "audit#{System.unique_integer([:positive])}@example.com"})

      user = user |> User.confirm_changeset() |> Repo.update!()
      {:ok, account} = Accounts.create_account_with_owner(%{name: "Audit"}, user)
      access = ProductionReader.reader(user, account)
      ProductionReader.approve(access, account, scenario.origin)

      template = List.last(scenario.policy[:accounts])
      tenant = %{template | id: account.id}
      {:ok, policy} = Policy.parse(Keyword.put(scenario.policy, :accounts, [tenant]))

      conn = ProductionReader.connect(access.token, account, ingress(:incident))

      request = %{
        deployment: policy.deployment,
        reason: :investigation,
        operation: :incident,
        runtime_id: nil
      }

      sources = %{pin: fn -> Policy.pin(policy) end, now: fn -> scenario.now end}

      %{
        conn: conn,
        policy: policy,
        request: request,
        sources: sources,
        access: access,
        user: user
      }
    end

    test "one committed attempt before work and one projected terminal before delivery", c do
      assert {:ok, :partial, "canary"} =
               read(c, fn _, id ->
                 assert [%{request_id: ^id, disposition: :attempt}] = rows()

                 {:ok, :partial, "canary",
                  %{bytes: 6, gap_codes: [:event_limit], incident_id: c.id}}
               end)

      assert [attempt, event] = rows()
      minimal(attempt)
      assert event.request_id == attempt.request_id
      assert event.actor == :agent
      assert event.user_id == c.user.id
      assert event.grant_id == c.access.grant.id
      assert event.deployment == c.policy.deployment
      assert event.generation == c.policy.generation
      assert event.purpose == :investigation
      assert event.disposition == :partial
      assert event.gap_codes == ["event_limit"]
      assert event.incident_id == c.id
      assert event.bytes == 6
      assert event.elapsed_us >= 0
      refute inspect(event) =~ "canary"
      refute inspect(event) =~ c.access.token
      assert %{status: 200} = send_resp(c.conn, 200, "canary")
      assert [attempt, event] == rows()
    end

    test "direct calls use fresh attempts and the same gate with no ingress state", c do
      conn = %{c.conn | private: Map.delete(c.conn.private, :runtime_audit)}

      assert {:ok, :complete, :result} =
               read(%{c | conn: conn}, fn _, _ ->
                 {:ok, :complete, :result, %{bytes: 8, gap_codes: [], incident_id: c.id}}
               end)

      assert [initial, attempt, complete] = rows()
      assert initial.request_id != attempt.request_id
      assert complete.request_id == attempt.request_id
      assert complete.disposition == :complete
    end

    test "operation examples record the reader and never an incident", c do
      c = %{
        c
        | conn: %{c.conn | private: Map.delete(c.conn.private, :runtime_audit)},
          request: %{c.request | operation: :operation_examples}
      }

      assert {:ok, :complete, :result} =
               read(c, fn _, _ ->
                 {:ok, :complete, :result, %{bytes: 8, gap_codes: []}}
               end)

      assert %{
               operation: :operation_examples,
               disposition: :complete,
               purpose: :investigation,
               bytes: 8,
               runtime_id: nil,
               incident_id: nil,
               observation_id: nil
             } = event = List.last(rows())

      assert event.grant_id == c.access.grant.id

      assert {:error, :interrupted} =
               read(c, fn _, _ ->
                 {:ok, :complete, :secret, %{bytes: 8, gap_codes: [], incident_id: c.id}}
               end)

      assert Enum.all?(rows(), &is_nil(&1.incident_id))
    end

    test "a real terminal insert failure withholds the payload", c do
      reject("partial")

      assert capture_log(fn ->
               assert {:error, :audit_unavailable} =
                        read(c, fn _, _ ->
                          {:ok, :partial, "canary",
                           %{bytes: 6, gap_codes: [:event_limit], incident_id: c.id}}
                        end)
             end) =~ "Runtime audit unavailable"

      assert %{status: 503, resp_body: ""} = send_resp(c.conn, 200, "canary")
      assert [%{disposition: :attempt}] = rows()
    end

    test "interruption stores no exception text or unverified resource", c do
      assert {:error, :interrupted} = read(c, fn _, _ -> raise "canary" end)
      assert [_, %{disposition: :interrupted, incident_id: nil}] = rows()
      refute inspect(rows()) =~ "canary"
    end

    test "malformed summaries cannot persist caller strings or release data", c do
      assert {:error, :interrupted} =
               read(c, fn _, _ ->
                 {:ok, :complete, :secret, %{bytes: 42, gap_codes: ["canary"], incident_id: c.id}}
               end)

      refute inspect(rows()) =~ "canary"
    end

    test "post-dispatch rate rejection records verified principal without the target", c do
      assert {:error, :rate_limited} = read(c, fn _, _ -> {:error, :rate_limited} end)
      assert %{status: 429} = send_resp(c.conn, 429, "")
      assert [_, %{actor: :agent, reason: :rate_limited, incident_id: nil}] = rows()
    end
  end

  defp read(c, work), do: Audit.read(c.policy, c.conn, c.request, c.sources, work)
end
