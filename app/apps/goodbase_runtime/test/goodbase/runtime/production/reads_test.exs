defmodule GoodBase.Runtime.Production.ReadsTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import GoodBase.TestEnv, only: [put_env_on_exit: 3]

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, Repo}
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Runtime.Fixtures
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.Access.{Approvals, Lease}
  alias GoodBase.Runtime.Production.{Audit, EventBuffer, Policy, Reads, Release}
  alias GoodBase.Runtime.Production.Directory.{Registration, Storage}
  alias GoodBase.Runtime.Production.EventBuffer.Admission
  alias GoodBase.Runtime.Production.IncidentService.Reader
  alias GoodBase.Runtime.Production.Reads.Cursor

  alias GoodBase.Runtime.Production.Storage.{
    AccessEvent,
    Incident,
    NodeRegistration,
    PolicyPin,
    Quota
  }

  alias GoodBase.Runtime.ProductionReader

  setup tags do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    a = tenant()
    b = if tags[:shared_grant], do: tenant(a), else: tenant()

    config = [
      enabled: true,
      policy_version: 1,
      deployment: "test",
      accounts: [a.config, b.config],
      limits: Map.get(tags, :limits, %{})
    ]

    {:ok, policy} = Policy.parse(config)

    Repo.insert!(struct!(PolicyPin, Policy.pin(policy)))
    %{a: a, b: b, policy: policy, config: config}
  end

  defp tenant do
    n = System.unique_integer([:positive])
    {:ok, user} = Accounts.register_user(%{email: "history#{n}@example.com"})
    user = user |> User.confirm_changeset() |> Repo.update!()
    tenant(user, &ProductionReader.reader(user, &1))
  end

  defp tenant(%{user: user, access: access}) do
    tenant(user, fn account ->
      ProductionReader.approve(access, account)
      %{access | conn: ProductionReader.connect(access.token, account)}
    end)
  end

  defp tenant(user, connect) do
    n = System.unique_integer([:positive])
    {:ok, account} = Accounts.create_account_with_owner(%{name: "History #{n}"}, user)
    access = connect.(account)

    %{
      conn: access.conn,
      id: account.id,
      user: user,
      account: account,
      access: access,
      config: %{id: account.id, rules: [], aliases: %{{"Settings", "save"} => "orders.save"}}
    }
  end

  defp boot(c, opts \\ []) do
    id = Context.id("ri_")

    sources = %{pin: fn -> Storage.pin("test") end, ledger_ready: &Audit.ready/0}

    lease =
      start_supervised!({Lease, policy: c.policy, sources: sources}, id: {id, :lease})

    buffer =
      start_supervised!(
        {EventBuffer, policy: c.policy, runtime_id: id, lease: lease, grace_ms: 0},
        id: {id, :buffer}
      )

    handles =
      for tenant <- [c.a, c.b], into: %{} do
        {:ok, handle} = EventBuffer.bind(buffer, tenant.id)
        {tenant.id, handle}
      end

    options = [
      policy: c.policy,
      buffer: buffer,
      runtime_id: id,
      release_id: "release",
      cursor_key: :crypto.strong_rand_bytes(32)
    ]

    server = start_supervised!({Reads, Keyword.merge(options, opts)}, id: id)
    assert :ok == Reads.heartbeat(server, lease)
    %{server: server, id: id, lease: lease, handles: handles}
  end

  defp stage(boot, tenant, count \\ 1) do
    handle = boot.handles[tenant.id]
    frame = %{root: Context.id("root_"), span: Context.id("sp_"), emitter: Context.id("em_")}
    source = {:live_view, "Settings", "save"}
    measurements = %{total_time: native(42), query_time: native(30)}

    metadata = %{
      type: :ecto_sql_query,
      repo: Repo,
      query: "SELECT never-disclose",
      result: {:ok, nil}
    }

    query = {:query, measurements, metadata}

    inputs =
      [{source, :start, nil, nil}] ++ List.duplicate(query, count) ++ [{source, :stop, 900, nil}]

    for {input, n} <- Enum.with_index(inputs, 1),
        do: assert(:ok = Fixtures.record(handle, Map.put(frame, :seq, n), input))
  end

  defp native(us), do: System.convert_time_unit(us, :microsecond, :native)

  defp read(boot, tenant, operation, args \\ %{}, target \\ nil) do
    id = if operation in [:observations, :observation], do: target || boot.id
    request = %{deployment: "test", operation: operation, reason: :investigation, runtime_id: id}
    Reads.read(boot.server, tenant.conn, request, args)
  end

  test "only the affected tenant sees collector and probe gaps in history and audit", c do
    boot = boot(c)
    %{token: {table, ref}} = boot.handles[c.a.id]
    handle = Admission.lookup(table, ref)

    for reason <- [:sampling, :overload],
        do: assert(:ok == Admission.charge(handle, reason))

    assert {:ok, :partial, page} = read(boot, c.a, :observations)
    codes = Enum.map(page["coverage"]["gaps"], & &1["code"])
    assert "sampling" in codes
    assert "collector_overflow" in codes

    assert Repo.get_by!(AccessEvent, request_id: page["request_id"], disposition: :partial).gap_codes ==
             codes

    assert {:ok, :partial, other} = read(boot, c.b, :observations)
    assert [%{"code" => "incomplete"}] = other["coverage"]["gaps"]
  end

  test "registration recovers after an ahead-of-database heartbeat without hiding the node", c do
    boot = boot(c)
    row = Repo.get_by!(NodeRegistration, runtime_id: boot.id)
    future = DateTime.add(row.last_seen_at, 30)

    Repo.update!(
      Ecto.Changeset.change(row, last_seen_at: future, expires_at: DateTime.add(future, 15))
    )

    assert :ok = Reads.heartbeat(boot.server, boot.lease)
    scope = Registration.scope(Policy.pin(c.policy))
    store = Storage.callbacks(boot.id, "release", boot.lease)
    assert {:ok, renewed} = store.fetch.(scope, boot.id)
    assert DateTime.before?(renewed.last_seen, future)
    assert DateTime.diff(renewed.expires_at, renewed.last_seen) == 15
    assert {:ok, :partial, _} = read(boot, c.a, :nodes)
  end

  test "local discovery and sealed evidence isolate two tenants on two boots", c do
    first = boot(c)
    second = boot(c)
    for boot <- [first, second], tenant <- [c.a, c.b], do: stage(boot, tenant)

    for boot <- [first, second] do
      assert {:ok, :partial, nodes} = read(boot, c.a, :nodes)
      assert [%{"runtime_id" => id}] = nodes["data"]["nodes"]
      assert id == boot.id
      assert nodes["runtime_id"] == nil
      assert {:ok, :partial, page} = read(boot, c.a, :observations)

      assert [%{"observation_id" => obs, "action" => "orders.save"}] =
               page["data"]["observations"]

      assert {:ok, :partial, detail} = read(boot, c.a, :observation, %{"id" => obs})
      assert detail["data"]["db"]["query_time_us"] == 30
      assert detail["data"]["db"]["total_time_us"] == 42
      assert is_nil(detail["data"]["db"]["queue_time_us"])
      assert Enum.map(detail["data"]["events"], & &1["seq"]) == ~w(1 2 3)
      json = Jason.encode!(detail)
      refute json =~ "never-disclose"
      refute json =~ c.a.id
      refute json =~ "emitter"

      terminal =
        Repo.get_by!(AccessEvent, request_id: detail["request_id"], disposition: :partial)

      assert terminal.bytes == byte_size(json)
      assert terminal.observation_id == obs
      assert terminal.account_id == c.a.id
      assert {:error, :not_found} = read(boot, c.b, :observation, %{"id" => obs})
    end

    assert {:error, :node_unavailable} = read(first, c.a, :observations, %{}, second.id)
    assert {:error, :store_unavailable} = read(first, c.a, :incidents)
  end

  test "cursor pins a sealed page, scope and filter, and a stale boot is rejected", c do
    offset = :atomics.new(1, [])
    b = boot(c, now: fn -> DateTime.add(DateTime.utc_now(), :atomics.get(offset, 1)) end)
    stage(b, c.a)
    stage(b, c.a)
    assert {:ok, :partial, first} = read(b, c.a, :observations, %{"limit" => 1})
    cursor = first["next_cursor"]
    assert is_binary(cursor)
    stage(b, c.a)
    args = %{"limit" => 1, "cursor" => cursor}
    assert {:ok, :partial, next} = read(b, c.a, :observations, args)
    assert next["as_of"] == first["as_of"]
    assert next["next_cursor"] == nil
    refute next["data"] == first["data"]
    assert {:error, :invalid_request} = read(b, c.b, :observations, args)

    assert {:error, :invalid_request} =
             read(b, c.a, :observations, Map.put(args, "action", "orders.save"))

    assert {:error, :invalid_request} =
             read(b, c.a, :observations, %{args | "cursor" => cursor <> "a"})

    assert {:error, :invalid_request} = read(b, c.a, :observations, %{"limit" => "1"})
    :atomics.put(offset, 1, 60)
    assert {:error, :invalid_request} = read(b, c.a, :observations, args)
    assert {:ok, :partial, _} = read(b, c.a, :nodes)
    registration = Repo.get_by!(NodeRegistration, runtime_id: b.id)

    Repo.update!(
      Ecto.Changeset.change(registration,
        last_seen_at: DateTime.add(registration.last_seen_at, -30),
        expires_at: DateTime.add(registration.expires_at, -30)
      )
    )

    assert {:error, :node_unavailable} = read(b, c.a, :observations)
  end

  @tag limits: %{response_bytes: 2000}
  test "complete admitted facts survive detail trimming", c do
    b = boot(c)
    stage(b, c.a, 20)
    assert {:ok, :partial, page} = read(b, c.a, :observations)
    [row] = page["data"]["observations"]
    assert {:ok, :partial, detail} = read(b, c.a, :observation, %{"id" => row["observation_id"]})
    assert byte_size(Jason.encode!(detail)) <= 2000
    assert detail["coverage"]["truncated"]
    assert length(detail["data"]["events"]) < 22
    assert detail["data"]["db"]["observed_queries"] == 20
    assert detail["data"]["db"]["query_samples"] == 20
    assert detail["data"]["db"]["query_time_us"] == 600
  end

  test "revocation prevents renewal and disclosure, with a durable denial", c do
    b = boot(c)
    stage(b, c.a)
    assert :ok = ProductionReader.revoke(c.b.access)
    assert {:error, :forbidden} = read(b, c.b, :nodes)
    denied = Repo.get_by!(AccessEvent, reason: :forbidden)
    assert Repo.get_by!(AccessEvent, request_id: denied.request_id, disposition: :attempt)
    GenServer.stop(b.lease)
    assert {:error, :forbidden} = Reads.heartbeat(b.server, b.lease)
    assert {:error, :not_found} = read(b, c.a, :observations)
    assert {:ok, :partial, nodes} = read(b, c.a, :nodes)
    assert nodes["data"]["nodes"] == []
    Repo.update_all(PolicyPin, set: [enabled: false])
    assert {:error, :policy_unavailable} = read(b, c.a, :nodes)
    assert Repo.aggregate(NodeRegistration, :count) == 1
  end

  test "an OAuth grant that changes or ends during a read is never disclosed", c do
    parent = self()

    b =
      boot(c,
        incidents: fn _, _ ->
          send(parent, {:reading, self()})

          receive do
            :finish -> incident_page()
          end
        end
      )

    for {tenant, change} <- [
          {c.a, &ProductionReader.advance/1},
          {c.b, &ProductionReader.revoke/1}
        ] do
      task = Task.async(fn -> read(b, tenant, :incidents) end)
      assert_receive {:reading, worker}, 500
      change.(tenant.access)
      send(worker, :finish)
      assert {:error, :forbidden} = Task.await(task)
    end
  end

  @tag limits: %{grant_reads_per_minute: 1}
  test "grant rate is shared between boots and denied work is audited", c do
    first = boot(c)
    second = boot(c)
    assert {:ok, :partial, _} = read(first, c.a, :nodes)
    assert {:error, :rate_limited} = read(second, c.a, :nodes)
    assert Repo.get_by!(AccessEvent, reason: :rate_limited).account_id == c.a.id
    assert {:ok, :partial, _} = read(second, c.b, :nodes)
  end

  @tag :shared_grant
  @tag limits: %{grant_reads_per_minute: 1}
  test "one login approved for two accounts has a quota and an audit trail in each", c do
    grant = c.a.access.grant.id
    assert c.b.access.grant.id == grant
    boot = boot(c)

    for tenant <- [c.a, c.b] do
      assert {:ok, :partial, page} = read(boot, tenant, :nodes)
      delivered = Repo.get_by!(AccessEvent, request_id: page["request_id"], disposition: :partial)
      assert {delivered.account_id, delivered.grant_id} == {tenant.id, grant}
    end

    assert {:error, :rate_limited} = read(boot, c.a, :nodes)
    denied = Repo.get_by!(AccessEvent, reason: :rate_limited)
    assert {denied.account_id, denied.grant_id} == {c.a.id, grant}

    quotas = from(q in Quota, where: q.grant_id == ^grant, select: {q.account_id, q.count})
    assert Enum.sort(Repo.all(quotas)) == Enum.sort([{c.a.id, 1}, {c.b.id, 1}])
  end

  @tag :shared_grant
  test "a login ends in one account with its approval and in both when signed out", c do
    boot = boot(c)
    for tenant <- [c.a, c.b], do: assert({:ok, :partial, _} = read(boot, tenant, :nodes))
    scope = Scope.for_user(Repo.get!(User, c.a.user.id))
    # Approvals read the policy a running generation booted with.
    put_env_on_exit(:goodbase_runtime, GoodBase.Runtime.Production, c.config)

    put_env_on_exit(:goodbase_runtime, Release,
      trusted_tls: true,
      release_id: "release",
      cursor_key: :crypto.strong_rand_bytes(32)
    )

    start_supervised!(Release)
    :sys.get_state(Release)
    {:ok, _} = Approvals.revoke(scope, c.a.access.grant.id, c.a.id)
    assert {:error, :forbidden} = read(boot, c.a, :nodes)
    assert {:ok, :partial, _} = read(boot, c.b, :nodes)
    assert :ok = ProductionReader.revoke(c.a.access)
    for tenant <- [c.a, c.b], do: assert({:error, :forbidden} = read(boot, tenant, :nodes))
  end

  test "authenticated forwarding selects only the requested writer and rejects replay", c do
    routes = :ets.new(:routes, [:public])

    transport = %{
      mode: :authenticated_encrypted,
      key: :crypto.strong_rand_bytes(32),
      reachable?: fn boot -> :ets.member(routes, boot) end,
      claim: fn boot, nonce, expiry ->
        if :ets.insert_new(routes, {{boot, nonce}, expiry}), do: :ok, else: :error
      end,
      send: fn id, packet ->
        :ets.insert(routes, {:packet, packet})
        Reads.accept(:ets.lookup_element(routes, id, 2), packet)
      end
    }

    ingress = boot(c, transport: transport)
    target = boot(c, transport: transport)
    :ets.insert(routes, {target.id, target.server})
    stage(target, c.a)
    assert {:ok, :complete, nodes} = read(ingress, c.a, :nodes)
    assert length(nodes["data"]["nodes"]) == 2
    assert {:ok, :partial, page} = read(ingress, c.a, :observations, %{}, target.id)
    assert page["runtime_id"] == target.id
    assert [_] = page["data"]["observations"]
    packet = :ets.lookup_element(routes, :packet, 2)
    refute inspect(packet, limit: :infinity) =~ c.a.access.token
    assert {:error, :forbidden} = Reads.accept(target.server, packet)
    assert {:ok, :partial, empty} = read(ingress, c.a, :observations)
    assert [] == empty["data"]["observations"]
  end

  @tag limits: %{account_reads: 1}
  test "stored reads bypass live registrations, hold a shared slot and require terminal authorization",
       c do
    parent = self()

    callback = fn grant, args ->
      send(parent, {:reading, self(), grant.binding.account_id, args})

      receive do
        :finish -> incident_page()
      end
    end

    first = boot(c, incidents: callback)
    other = boot(c)
    Repo.delete_all(NodeRegistration)
    task = Task.async(fn -> read(first, c.a, :incidents, %{"limit" => 3}) end)
    assert_receive {:reading, pid, account, %{"limit" => 3}}, 500
    assert account == c.a.id
    assert {:error, :rate_limited} = read(other, c.a, :nodes)
    send(pid, :finish)
    assert {:ok, :complete, reply} = Task.await(task)
    assert reply["runtime_id"] == nil
    assert reply["coverage"]["scope"] == "production_incident"
    assert reply["data"]["incidents"] == []
    assert {:error, :invalid_request} = read(first, c.a, :incidents, %{"unknown" => 1})
    task = Task.async(fn -> read(first, c.a, :incidents) end)
    assert_receive {:reading, worker, ^account, %{}}, 500
    assert :ok = ProductionReader.revoke(c.a.access)
    send(worker, :finish)
    assert {:error, :forbidden} = Task.await(task)
  end

  defp incident_page do
    {:ok,
     %{
       data: %{
         "runtime_id" => nil,
         "observations" => nil,
         "incidents" => [],
         "suppression" => nil
       },
       as_of: DateTime.to_iso8601(DateTime.utc_now()),
       next_cursor: nil,
       omitted: [],
       coverage: %{
         "scope" => "production_incident",
         "complete" => true,
         "truncated" => false,
         "gaps" => []
       },
       summary: %{gap_codes: []}
     }}
  end

  test "cursor renewal never extends the initial minute or changes authorization", c do
    secret = :crypto.strong_rand_bytes(32)
    now = DateTime.utc_now()
    boot = Context.id("ri_")

    grant = %{
      binding: %{runtime_id: boot, account_id: c.a.id, grant_id: c.a.access.grant.id},
      policy: Policy.pin(c.policy)
    }

    id = Context.id(Context.id("obs_") <> "_")
    keyset = %{before: {DateTime.to_iso8601(now), id}, as_of: 8}
    {:ok, first} = Cursor.open(secret, grant, %{}, now)
    args = %{"cursor" => Cursor.encode(first, keyset)}
    {:ok, next} = Cursor.open(secret, grant, args, DateTime.add(now, 59))
    assert next.opts == keyset
    again = %{"cursor" => Cursor.encode(next, keyset)}
    assert {:error, :invalid_request} = Cursor.open(secret, grant, again, DateTime.add(now, 60))

    for different <- [
          put_in(grant.binding.runtime_id, Context.id("ri_")),
          put_in(grant.binding.grant_id, c.b.access.grant.id),
          put_in(grant.policy.generation, 2)
        ] do
      assert {:error, :invalid_request} = Cursor.open(secret, different, args, now)
    end
  end

  @tag limits: %{node_reads: 1, node_ms: 150}
  test "node admission sheds excess work and cancels a stalled callback", c do
    caller = self()

    b =
      boot(c,
        incidents: fn _, _ ->
          send(caller, {:started, self()})

          receive do
            :never -> incident_page()
          end
        end
      )

    task = Task.async(fn -> read(b, c.a, :incidents) end)
    assert_receive {:started, pid}, 500
    ref = Process.monitor(pid)
    assert {:error, :rate_limited} = read(b, c.b, :nodes)
    assert {:error, :deadline} = Task.await(task)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert {:ok, :partial, _} = read(b, c.b, :nodes)
  end

  test "stored detail is bound to its requested and audited id without a live origin", c do
    id = Context.id("inc_")

    callback = fn %{binding: %{operation: :incident}}, _args ->
      {:ok, result} = incident_page()

      data = %{
        "incident_id" => id,
        "runtime_id" => Context.id("ri_"),
        "release_id" => "previous",
        "observation_id" => Context.id(Context.id("obs_") <> "_"),
        "action" => "orders.save",
        "rule_id" => "slow",
        "triggered_at" => result.as_of,
        "attachment" => %{"state" => "off", "occurrence_id" => nil}
      }

      {:ok, %{result | data: data, summary: %{incident_id: id, gap_codes: []}}}
    end

    b = boot(c, incidents: callback)
    Repo.delete_all(NodeRegistration)
    assert {:ok, :complete, reply} = read(b, c.a, :incident, %{"id" => id})
    assert reply["data"]["incident_id"] == id
    assert is_nil(reply["runtime_id"])
    assert Repo.get_by!(AccessEvent, disposition: :complete).incident_id == id
    assert {:error, :store_unavailable} = read(b, c.a, :incident, %{"id" => Context.id("inc_")})
  end

  defp incident_reader(c) do
    pin = Policy.pin(c.policy)

    state = %{
      ctx: %{
        policy: c.policy,
        pin: pin,
        limits: Policy.limits(c.policy),
        sources: %{pin: fn -> Storage.pin("test") end}
      },
      links: nil,
      suppression: %{},
      operation_drops: %{},
      since: DateTime.utc_now(),
      key: :crypto.strong_rand_bytes(32)
    }

    boot(c, incidents: &Reader.read(state, &1, &2))
  end

  @tag :shared_grant
  test "invitation pages bind the same OAuth reader to one account and recheck revocation", c do
    b = incident_reader(c)
    stop = %{DateTime.utc_now(:second) | second: 0}
    start = DateTime.add(stop, -60)

    args = %{
      "operation" => "members.invite",
      "revision" => "1",
      "build" => "B+1",
      "from" => DateTime.to_iso8601(start),
      "to" => DateTime.to_iso8601(stop),
      "limit" => 1
    }

    invite = %{
      "status" => "complete",
      "name" => "members.invite",
      "revision" => 1,
      "build_id" => "B+1",
      "duration_us" => 12,
      "outcome" => "invalid",
      "completed_at" => DateTime.to_iso8601(%{start | microsecond: {1, 6}})
    }

    ids = for _ <- 1..2, do: enriched_incident(c, invite).id
    other = enriched_incident(%{c | a: c.b}, invite)

    assert {:ok, :partial, page} = read(b, c.a, :operation_examples, args)

    assert %{
             "schema" => "runtime.operation_examples.v1",
             "redaction" => "prod-operation-v1",
             "data" => %{"examples" => [%{"incident_id" => id, "operation" => ^invite}]}
           } = page

    assert id == Enum.max(ids)
    assert {:ok, :partial, second} = read(b, c.b, :operation_examples, args)
    assert [%{"incident_id" => other_id}] = second["data"]["examples"]
    assert other_id == other.id
    assert is_binary(page["next_cursor"])
    next = Map.put(args, "cursor", page["next_cursor"])
    assert {:error, :invalid_request} = read(b, c.b, :operation_examples, next)
    assert :ok = ProductionReader.revoke(c.a.access)
    assert {:error, :forbidden} = read(b, c.a, :operation_examples, next)
  end

  test "an enriched incident keeps the v1 envelope and omits its private detail", c do
    row = enriched_incident(c)
    b = incident_reader(c)
    assert {:ok, :complete, detail} = read(b, c.a, :incident, %{"id" => row.id})
    assert {:ok, :complete, page} = read(b, c.a, :incidents)
    assert detail["data"]["incident_id"] == row.id
    assert [%{"incident_id" => id}] = page["data"]["incidents"]
    assert id == row.id

    for reply <- [detail, page] do
      assert %{"schema" => "runtime.production.v1", "redaction" => "prod-v1"} = reply
      refute Jason.encode!(reply) =~ ~r/build_id|ambiguous/
    end

    assert {:error, :not_found} = read(b, c.b, :incident, %{"id" => row.id})
  end

  defp enriched_incident(c, invite \\ %{"status" => "ambiguous"}) do
    at = DateTime.add(DateTime.utc_now(), -2)
    stamp = DateTime.to_iso8601(at)
    "ep_" <> suffix = epoch = Context.id("ep_")
    trigger = Context.id("ev_")

    evidence = %{
      "revision" => Context.id("rev_"),
      "duration_us" => 1_000_000,
      "threshold_us" => 750_000,
      "db" => %{"observed_queries" => 0, "timed_queries" => 0, "query_time_us" => 0},
      "coverage" => %{
        "requested" => [stamp, stamp],
        "observed" => [stamp, stamp],
        "gaps" => [],
        "sources" => %{"db" => "complete", "liveview" => "complete", "trace" => "disabled"},
        "complete" => true,
        "omitted" => 0,
        "truncated" => false
      },
      "events" => [
        %{
          "event_id" => trigger,
          "seq" => "1",
          "kind" => "lv.event",
          "phase" => "stop",
          "at" => stamp,
          "duration_us" => 1_000_000
        }
      ],
      "operation" => invite
    }

    Repo.insert!(%Incident{
      id: Context.id("inc_"),
      deployment: "test",
      account_id: c.a.id,
      generation: 1,
      runtime_id: Context.id("ri_"),
      release_id: "release",
      epoch: epoch,
      root_id: Context.id("root_"),
      rule_id: "slow",
      action: "orders.save",
      observation_id: Context.id("obs_" <> suffix <> "_"),
      trigger_event_id: trigger,
      triggered_at: at,
      expires_at: DateTime.add(at, 600),
      reserved_at: at,
      pending_until: DateTime.add(at, 15),
      reserved_bytes: 49_152,
      projection: "prod-operation-v1"
    })
    |> Ecto.Changeset.change(
      state: :sealed,
      sealed_at: at,
      reserved_bytes: nil,
      pending_until: nil,
      evidence: evidence,
      encoded_bytes: byte_size(Jason.encode!(evidence))
    )
    |> Repo.update!()
  end

  test "a failed terminal ledger insert never releases the projection", c do
    b = boot(c)

    Repo.query!(
      "ALTER TABLE runtime_access_events ADD CONSTRAINT deny_delivery CHECK (disposition <> 'partial') NOT VALID"
    )

    assert {:error, :audit_unavailable} = read(b, c.a, :nodes)
    assert [%{disposition: :attempt}] = Repo.all(AccessEvent)
  end
end
