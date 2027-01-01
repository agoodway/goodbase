defmodule GoodBase.Runtime.Production.ContractTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias GoodBase.Runtime.IncidentSink
  alias GoodBase.Runtime.Production.{Ledger, Policy, TenantGrant}

  @units %{
    {"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add",
    {"GoodBaseWeb.AccountUsersLive", "delete"} => "members.remove"
  }

  setup_all do
    {scenario, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    {:ok, policy} = Policy.parse(scenario.policy)
    [a, b] = scenario.principals
    [first, second] = scenario.observations

    Map.merge(scenario, %{
      config: scenario.policy,
      policy: policy,
      active: Policy.pin(policy),
      a: a,
      b: b,
      first: first,
      second: second
    })
  end

  defp request(principal, operation, boot \\ nil) do
    TenantGrant.bind(
      %{
        deployment: "shop-prod",
        operation: operation,
        runtime_id: boot,
        reason: :investigation
      },
      principal
    )
  end

  defp read(c, request, principal),
    do: TenantGrant.read(c.policy, c.active, request, principal, c.now)

  test "missing and disabled inputs never yield a policy", c do
    for config <- [nil, [], [enabled: false]], do: assert(:disabled == Policy.parse(config))

    assert {:error, :invalid_policy} = Policy.parse([enabled: true] ++ c.config)

    for option <- [
          [deployment: "*"],
          [policy_version: 0],
          [accounts: []],
          [accounts: [hd(c.config[:accounts]) | :invalid]],
          [limits: %{node_reads: 9}],
          [limits: %{event_bytes: 0}],
          [limits: %{unknown: 1}],
          [trace: true],
          [enabled: false]
        ] do
      assert {:error, :invalid_policy} =
               Policy.parse(Keyword.merge(c.config, option))
    end
  end

  test "effective ceilings and generation digest are stable", c do
    assert Policy.limits(c.policy).node_reads == 8
    assert {:ok, same} = Policy.parse(Enum.reverse(c.config))
    assert Policy.pin(same) == c.active
    assert {:ok, lower} = Policy.parse(Keyword.put(c.config, :limits, %{node_reads: 1}))
    assert Policy.limits(lower).node_reads == 1
    refute Policy.pin(lower).digest == c.active.digest
    assert :error = Policy.account(lower, c.active, c.a.account_id)
  end

  test "capturing units defaults to none without changing the digest", c do
    [a, b] = c.config[:accounts]
    accounts = Map.new([a, b], &{&1.id, &1})
    v1 = {:v1, "shop-prod", 7, Policy.limits(c.policy), accounts}
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(v1, [:deterministic]))
    assert c.active.digest == Base.encode16(hash, case: :lower)

    a = Map.put(a, :aliases, @units)

    parse = fn units ->
      Policy.parse(Keyword.put(c.config, :accounts, [Map.put(a, :capture_units, units), b]))
    end

    {:ok, without} = Policy.parse(Keyword.put(c.config, :accounts, [a, b]))
    assert {:ok, none} = parse.([])
    assert Policy.pin(none) == Policy.pin(without)

    assert {:ok, one} = parse.(["members.add"])
    refute Policy.pin(one).digest == Policy.pin(none).digest
    assert :error = Policy.account(one, Policy.pin(none), a.id)

    assert {:ok, two} = parse.(["members.add", "members.remove"])
    assert {:ok, reversed} = parse.(["members.remove", "members.add"])
    assert Policy.pin(two) == Policy.pin(reversed)
    refute Policy.pin(two).digest == Policy.pin(one).digest

    for invalid <- [nil, true, "members.add", [:members], [nil], ["members.add", "members.add"]] do
      assert {:error, :invalid_policy} = parse.(invalid)
    end
  end

  # Computed at 9b5bc34, before capture existed. Explicit policies keep their digests.
  test "explicit policies keep the digests they had before the capture shorthand", c do
    [a, b] = c.config[:accounts]
    crash = %{id: "crash", kind: :liveview_exception, action: "members.add"}
    captured = Map.merge(a, %{aliases: @units, capture_units: ["members.add"], rules: [crash]})
    slow = %{id: "slow", kind: :slow_liveview, action: "members.add", threshold_ms: 750}
    all = [accounts: :all, aliases: @units, capture_units: ["members.add"], rules: [slow]]

    for {config, digest} <- [
          {c.config, "0e99e06b4f5a3a54c29b00fa1c6f821466579dcf0c114d41f5850adcdb247fc4"},
          {Keyword.put(c.config, :accounts, [captured, b]),
           "61a34e5d0cb377834176d0946fa63c14a3e0bfc00c74c8a0d812480a9eb3fb6f"},
          {Keyword.delete(c.config, :accounts) ++ all,
           "ed99d239b307781e1f98db2dd64bccd6e5639e81b7ee4543a215bf8874688d6c"}
        ] do
      assert {:ok, policy} = Policy.parse(config)
      assert Policy.pin(policy).digest == digest
    end
  end

  test "capture expands to the rules and units it stands for, with the same digest", c do
    base = Keyword.delete(c.config, :accounts) ++ [accounts: :all]
    remove = %{{"GoodBaseWeb.AccountUsersLive", "delete"} => "members.remove"}

    shorthand =
      base ++
        [
          aliases: remove,
          capture: %{
            "members.remove" => [exceptions: true],
            "members.add" => [slow_ms: 900, exceptions: true]
          }
        ]

    rules = [
      %{id: "slow.members.add", kind: :slow_liveview, action: "members.add", threshold_ms: 900},
      %{id: "exception.members.add", kind: :liveview_exception, action: "members.add"},
      %{id: "exception.members.remove", kind: :liveview_exception, action: "members.remove"}
    ]

    explicit =
      base ++
        [aliases: remove, rules: rules, capture_units: ["members.remove", "members.add"]]

    reordered =
      base ++
        [
          capture: %{
            "members.add" => [exceptions: true, slow_ms: 900],
            "members.remove" => [exceptions: true]
          },
          aliases: remove
        ]

    assert {:ok, policy} = Policy.parse(shorthand)
    assert {:ok, same} = Policy.parse(explicit)
    assert {:ok, again} = Policy.parse(reordered)
    assert Policy.pin(policy) == Policy.pin(same)
    assert Policy.pin(policy) == Policy.pin(again)

    assert [{:all, settings}] = Policy.settings(policy)
    assert settings.rules == Enum.map(rules, &Map.put(&1, :link, :off))
    assert settings.capture_units == ["members.add", "members.remove"]

    assert Policy.captures(settings) == %{
             "members.add" => {"members.invite", 1},
             "members.remove" => {"members.remove", 1}
           }

    # The catalog's entry point joins the operator's alias, after hashing.
    assert settings.aliases == Map.merge(@units, remove)

    # An omitted trigger is off, so false and absent agree. A threshold is part of the digest.
    {:ok, slow} = Policy.parse(base ++ [capture: %{"members.add" => [slow_ms: 750]}])

    {:ok, off} =
      Policy.parse(base ++ [capture: %{"members.add" => [slow_ms: 750, exceptions: false]}])

    {:ok, other} = Policy.parse(base ++ [capture: %{"members.add" => [slow_ms: 751]}])
    assert Policy.pin(slow) == Policy.pin(off)
    refute Policy.pin(other).digest == Policy.pin(slow).digest
  end

  test "capture in one account's settings applies to that account only", c do
    [a, b] = c.config[:accounts]
    a = a |> Map.delete(:rules) |> Map.put(:capture, %{"members.add" => [exceptions: true]})
    assert {:ok, policy} = Policy.parse(Keyword.put(c.config, :accounts, [a, b]))
    pin = Policy.pin(policy)
    assert {:ok, settings} = Policy.account(policy, pin, a.id)

    assert settings.rules == [
             %{
               id: "exception.members.add",
               kind: :liveview_exception,
               action: "members.add",
               link: :off
             }
           ]

    assert Policy.captures(settings) == %{"members.add" => {"members.invite", 1}}
    assert {:ok, other} = Policy.account(policy, pin, b.id)
    assert Policy.captures(other) == %{}
  end

  test "capture refuses a bad entry and names the unit and the setting", c do
    base = Keyword.delete(c.config, :accounts) ++ [accounts: :all]

    for {capture, message} <- [
          {%{"members.add" => []}, ~s(capture "members.add" turns on no trigger)},
          {%{"members.add" => [exceptions: false]},
           ~s(capture "members.add" turns on no trigger)},
          {%{"members.add" => [slow_ms: 750, slow_ms: 800]},
           ~s(capture "members.add" sets [:slow_ms] twice)},
          {%{"members.add" => [exceptions: true, link: :existing]},
           ~s(capture "members.add" has the unknown setting :link)},
          {%{"members.add" => [slow_ms: 249]}, ~s(capture "members.add" slow_ms is 249)},
          {%{"members.add" => [slow_ms: 5_001]}, ~s(capture "members.add" slow_ms is 5001)},
          {%{"members.add" => [slow_ms: "750"]}, ~s(capture "members.add" slow_ms is "750")},
          {%{"members.add" => [exceptions: "yes"]},
           ~s(capture "members.add" exceptions is "yes")},
          {%{"members.add" => %{slow_ms: 750}}, ~s(capture "members.add" is %{slow_ms: 750})},
          {%{"members.nope" => [exceptions: true]},
           ~s(captured unit "members.nope" is not a unit in this build)},
          {%{"members.remove" => [exceptions: true]},
           ~s(captured unit "members.remove" has no page event)},
          {%{:members => [exceptions: true]}, "capture names :members, which is not a unit ID"},
          {["members.add"], ~s(capture is ["members.add"]. Use a map)}
        ] do
      log =
        capture_log(fn ->
          assert {:error, :invalid_policy} = Policy.parse(base ++ [capture: capture])
        end)

      assert log =~ message
    end
  end

  test "capture can't be mixed with rules or capture_units in one settings block", c do
    [a, b] = c.config[:accounts]
    capture = %{"members.add" => [exceptions: true]}
    base = Keyword.delete(c.config, :accounts) ++ [accounts: :all, capture: capture]

    for config <- [
          base ++ [rules: []],
          base ++ [capture_units: ["members.add"]],
          Keyword.put(c.config, :accounts, [Map.put(a, :capture, capture), b]),
          [{:capture, capture} | c.config]
        ] do
      log = capture_log(fn -> assert {:error, :invalid_policy} = Policy.parse(config) end)

      if config != [{:capture, capture} | c.config],
        do: assert(log =~ "capture can't be combined with rules or capture_units")
    end
  end

  test "only the account that captures a unit keeps its operation", c do
    [a, b] = c.config[:accounts]
    a = Map.merge(a, %{aliases: @units, capture_units: ["members.add"]})
    b = Map.put(b, :aliases, @units)
    {:ok, policy} = Policy.parse(Keyword.put(c.config, :accounts, [a, b]))

    captures =
      for id <- [a.id, b.id] do
        {:ok, account} = Policy.account(policy, Policy.pin(policy), id)
        Policy.captures(account)
      end

    assert captures == [%{"members.add" => {"members.invite", 1}}, %{}]
  end

  test "accounts are closed and name no readers", c do
    [a, _] = c.config[:accounts]

    for accounts <- [
          [a, a],
          [%{a | id: "*"}],
          [Map.put(a, :extra, true)],
          [Map.put(a, :readers, [])]
        ] do
      assert {:error, :invalid_policy} = Policy.parse(Keyword.put(c.config, :accounts, accounts))
    end
  end

  test "a policy for all accounts shares one set of settings with any valid ID", c do
    [a, _] = c.config[:accounts]
    base = Keyword.delete(c.config, :accounts)
    settings = [rules: a.rules, aliases: %{{"App.OrderLive", "save"} => "orders.save"}]
    all = base ++ [accounts: :all] ++ settings
    assert {:ok, policy} = Policy.parse(all)
    pin = Policy.pin(policy)
    [x, y] = for _ <- 1..2, do: Ecto.UUID.generate()
    assert {:ok, %{id: ^x} = shared} = Policy.account(policy, pin, x)
    assert Policy.account(policy, pin, y) == {:ok, %{shared | id: y}}
    assert shared.aliases == settings[:aliases]
    assert [{:all, _}] = Policy.settings(policy)

    for id <- ["*", :all, nil, String.upcase(x), a.id <> "\n"],
        do: assert(:error = Policy.account(policy, pin, id))

    assert :error = Policy.account(policy, %{pin | digest: "other"}, x)

    # The same settings for a list are another generation.
    assert {:ok, list} = Policy.parse(base ++ [accounts: [Map.new([id: x] ++ settings)]])
    refute Policy.pin(list).digest == pin.digest
    assert :error = Policy.account(list, Policy.pin(list), y)
    assert [{^x, _}] = Policy.settings(list)

    for invalid <- [
          Keyword.delete(all, :rules),
          Keyword.put(all, :rules, [%{kind: :other}]),
          Keyword.put(all, :aliases, []),
          Keyword.put(all, :capture_units, "members.add"),
          Keyword.put(all, :accounts, :any),
          Keyword.put(all, :accounts, [:all]),
          all ++ [id: x]
        ] do
      assert {:error, :invalid_policy} = Policy.parse(invalid)
    end

    for key <- [rules: [], aliases: %{}, capture_units: []] do
      assert {:error, :invalid_policy} = Policy.parse([key | c.config])
    end
  end

  test "typed rules preserve order, default links off and constrain optional sinks", c do
    [_, b] = c.config[:accounts]
    [slow] = b.rules
    failure = %{kind: :liveview_exception, id: "failure", link: :existing}
    parse = fn rules -> Policy.parse(Keyword.put(c.config, :accounts, [%{b | rules: rules}])) end
    assert {:ok, policy} = parse.([failure, Map.drop(slow, [:link, :threshold_ms])])

    assert {:ok, %{rules: [^failure, %{threshold_ms: 750, link: :off}]}} =
             Policy.account(policy, Policy.pin(policy), b.id)

    for rules <- [
          [slow, slow],
          [%{slow | action: "*"}],
          [%{slow | threshold_ms: 249}],
          [%{slow | threshold_ms: 5_001}],
          [%{slow | link: :existing}],
          [%{failure | link: :local_performance}],
          [Map.put(failure, :regex, "canary")],
          Enum.map(1..9, &%{slow | id: "rule-#{&1}"})
        ] do
      assert {:error, :invalid_policy} = parse.(rules)
    end
  end

  test "missing, mixed, unverified or excessive authority fails closed", c do
    req = request(c.a, :incident)
    assert {:ok, %{actor: :agent}} = read(c, req, c.a)

    for field <- Map.keys(c.a),
        do: assert({:error, :forbidden} == read(c, req, Map.delete(c.a, field)))

    for field <- Map.keys(req),
        do: assert({:error, :forbidden} == read(c, Map.delete(req, field), c.a))

    for {field, value} <- [
          kind: :service_api_key,
          kind: :session,
          kind: :service,
          kind: :admin,
          impersonating: true,
          account_active: false,
          superadmin: false,
          confirmed: false,
          kind: :superadmin_page,
          window: %{c.a.window | issued_at: DateTime.add(c.now, 1)},
          window: %{c.a.window | until: c.now},
          status: :revoked,
          scopes: [],
          scopes: ["api:write"],
          scopes: ["api:read", "api:write"],
          expires_at: nil,
          expires_at: c.now,
          account_id: c.b.account_id,
          grant_id: c.b.grant_id,
          grant_generation: 2,
          user_id: c.b.user_id,
          extra: "canary"
        ] do
      assert {:error, :forbidden} = read(c, req, Map.put(c.a, field, value))
    end

    for bad <- [
          %{req | operation: :trace},
          %{req | reason: :other},
          %{req | deployment: "other"},
          %{req | runtime_id: c.first.runtime_id},
          Map.put(req, :secret, "canary")
        ] do
      assert {:error, :forbidden} = read(c, bad, c.a)
    end
  end

  test "an access token ends the read grant before the approval does", c do
    expiry = DateTime.add(c.now, 5)
    principal = %{c.a | expires_at: expiry}
    req = request(principal, :nodes)
    assert {:ok, %{expires_at: ^expiry, binding: ^req}} = read(c, req, principal)
    assert {:error, :forbidden} = read(%{c | now: expiry}, req, principal)
    assert {:error, :forbidden} = read(c, %{req | token_expires_at: c.a.expires_at}, principal)

    later = %{c.a | expires_at: ~U[2026-12-15 00:00:00Z]}
    until = c.a.window.until
    assert {:ok, %{expires_at: ^until}} = read(c, request(later, :nodes), later)
  end

  test "a page reads retained evidence and never a live node", c do
    page = %{
      c.a
      | kind: :superadmin_page,
        grant_id: nil,
        grant_generation: nil,
        scopes: [],
        expires_at: c.a.window.until
    }

    for op <- [:incidents, :incident, :operation_examples],
        do: assert({:ok, %{actor: :human}} = read(c, request(page, op), page))

    assert {:error, :forbidden} = read(c, request(page, :nodes), page)

    for op <- [:observations, :observation],
        do: assert({:error, :forbidden} = read(c, request(page, op, c.first.runtime_id), page))

    for borrowed <- [%{grant_id: c.a.grant_id}, %{grant_generation: 1}, %{scopes: ["api:read"]}] do
      changed = Map.merge(page, borrowed)
      assert {:error, :forbidden} = read(c, request(changed, :incident), changed)
    end
  end

  test "operation examples need no boot and the investigation reason", c do
    req = request(c.b, :operation_examples)
    assert {:ok, %{binding: ^req} = grant} = read(c, req, c.b)
    assert :ok = TenantGrant.visible(grant, c.active, c.incident.id, c.incident, c.now)
    foreign = %{c.incident | account_id: c.a.account_id}
    assert c.hidden.result == TenantGrant.visible(grant, c.active, foreign.id, foreign, c.now)
    assert c.hidden.result == TenantGrant.visible(grant, c.active, c.second.id, c.second, c.now)

    for bad <- [
          %{req | reason: :incident},
          %{req | reason: :verification},
          %{req | runtime_id: c.second.runtime_id}
        ] do
      assert {:error, :forbidden} = read(c, bad, c.b)
    end

    assert {:error, :forbidden} = read(c, req, Map.merge(c.b, c.revocation))
  end

  test "revocation at delivery blocks the reader independently of capture", c do
    req = request(c.b, :incident)
    assert {:ok, %{actor: :agent}} = read(c, req, c.b)
    assert {:error, :forbidden} = read(c, req, Map.merge(c.b, c.revocation))
    assert {:error, :forbidden} = read(c, req, %{c.b | superadmin: false})
    assert {:error, :forbidden} = read(%{c | now: ~U[2026-12-13 16:00:00Z]}, req, c.b)
    assert {:error, :forbidden} = read(%{c | now: DateTime.add(c.origin, -1)}, req, c.b)
    status = %{account_id: c.b.account_id, active: true}

    assert {:ok, %{actor: :system} = system} =
             TenantGrant.capture(c.policy, c.active, c.trigger, status)

    assert {:error, :not_found} =
             TenantGrant.visible(system, c.active, c.incident.id, c.incident, c.now)

    for trigger <- [
          %{c.trigger | link: :existing},
          %{c.trigger | rule_id: "missing"},
          %{c.trigger | account_id: c.a.account_id},
          %{c.trigger | trigger_event_id: nil}
        ] do
      assert {:error, :forbidden} = TenantGrant.capture(c.policy, c.active, trigger, status)
    end

    assert {:error, :forbidden} =
             TenantGrant.capture(c.policy, c.active, c.trigger, %{status | active: false})
  end

  test "absent or superseded pins stop reads and capture", c do
    for pin <- [
          nil,
          %{c.active | enabled: false},
          %{c.active | generation: 6},
          %{c.active | digest: "stale"},
          %{c.active | deployment: "other"}
        ] do
      assert {:error, :forbidden} = read(%{c | active: pin}, request(c.b, :incident), c.b)

      assert {:error, :forbidden} =
               TenantGrant.capture(c.policy, pin, c.trigger, %{
                 account_id: c.b.account_id,
                 active: true
               })
    end
  end

  test "each live read requires its boot, tenant, deployment, projection and exact sealed row",
       c do
    for {principal, row, other} <- [{c.a, c.first, c.second}, {c.b, c.second, c.first}] do
      assert {:error, :forbidden} = read(c, request(principal, :observation), principal)
      assert {:ok, grant} = read(c, request(principal, :observation, row.runtime_id), principal)
      assert :ok = TenantGrant.visible(grant, c.active, row.id, row, c.now)

      for wrong <- [
            other,
            %{row | runtime_id: other.runtime_id},
            %{row | account_id: other.account_id},
            %{row | deployment: "other"},
            %{row | state: :pending},
            %{row | projection: "local-v1"}
          ] do
        assert {:error, :not_found} = TenantGrant.visible(grant, c.active, wrong.id, wrong, c.now)
      end
    end
  end

  test "delivery rejects old pins, expired grants, expired tokens and expired evidence independently",
       c do
    {:ok, grant} = read(c, request(c.b, :incident), c.b)
    stale = %{c.active | generation: 8}
    assert c.hidden.result == TenantGrant.visible(grant, stale, c.incident.id, c.incident, c.now)

    assert c.hidden.result ==
             TenantGrant.visible(grant, c.active, c.incident.id, c.incident, grant.expires_at)

    early = DateTime.add(c.now, 1)
    brief = %{c.b | expires_at: early}
    {:ok, short} = read(c, request(brief, :incident), brief)

    assert c.hidden.result ==
             TenantGrant.visible(short, c.active, c.incident.id, c.incident, early)

    expired = %{c.incident | expires_at: c.now}
    assert c.hidden.result == TenantGrant.visible(grant, c.active, expired.id, expired, c.now)
  end

  test "foreign, unknown and expired incidents are indistinguishable", c do
    {:ok, a} = read(c, request(c.a, :incident), c.a)
    {:ok, b} = read(c, request(c.b, :incident), c.b)
    assert :ok = TenantGrant.visible(b, c.active, c.incident.id, c.incident, c.now)

    assert c.hidden.result ==
             TenantGrant.visible(a, c.active, c.hidden.foreign, c.incident, c.now)

    assert c.hidden.result == TenantGrant.visible(a, c.active, c.hidden.unknown, nil, c.now)

    assert c.hidden.result ==
             TenantGrant.visible(b, c.active, c.hidden.unknown, c.incident, c.now)

    assert c.hidden.result ==
             TenantGrant.visible(b, c.active, c.incident.id, c.incident, c.hidden.expired_at)
  end

  test "only server metadata survives pre-auth denial", %{pre_auth: row} do
    assert {:ok, attempt} = Ledger.pre_auth(row.request_id, row.operation, row.at, :attempt)
    assert attempt == %{row | disposition: :attempt, reason: nil}
    assert {:ok, ^row} = Ledger.pre_auth(row.request_id, row.operation, row.at, row.reason)

    assert {:error, :invalid_attempt} =
             Ledger.pre_auth(row.request_id, row.operation, row.at, %{token: "canary"})

    assert {:error, :invalid_attempt} =
             Ledger.pre_auth("canary", row.operation, row.at, row.reason)

    assert {:error, :unauthenticated} = Ledger.delivery(row.reason, :error, :error)
    assert {:error, :interrupted} = Ledger.delivery(:interrupted, :ok, :ok)

    for outcome <- [:complete, :partial] do
      assert {:ok, ^outcome} = Ledger.delivery(outcome, :ok, :ok)
      assert {:error, :audit_unavailable} = Ledger.delivery(outcome, :error, :ok)
      assert {:error, :audit_unavailable} = Ledger.delivery(outcome, :ok, :error)
    end
  end

  test "capture publication requires the same commit as its ledger entry", c do
    assert c.trigger.observation_id == c.second.id
    assert c.trigger.runtime_id == c.second.runtime_id
    assert c.trigger.account_id == c.incident.account_id

    assert DateTime.add(c.terminal.triggered_at, Policy.limits(c.policy).retention_seconds) ==
             c.incident.expires_at

    for event <- [:reserved, :sealed, :abandoned, {:attachment, :unavailable}, :purged] do
      assert :ok = Ledger.transition(event, :ok)
      assert {:error, :audit_unavailable} = Ledger.transition(event, {:error, "canary"})
    end

    assert {:error, :invalid_transition} = Ledger.transition({:attachment, "canary"}, :ok)
  end

  defmodule LocalAdapter do
    @moduledoc false
    def capabilities(_tenant), do: [:existing]
    def attach(_tenant, _attachment), do: :pending
    def reverse_lookup(_tenant, _occurrence), do: :not_found
    def status(_tenant, _incident, _occurrence), do: :removed
  end

  test "an adapter needs only the structural callbacks", c do
    assert IncidentSink.available?(LocalAdapter)
    tenant = Map.take(c.trigger, [:deployment, :account_id])
    capabilities = LocalAdapter.capabilities(tenant)
    {:linked, occurrence} = c.missing_sink.previous

    assert :not_found =
             IncidentSink.reverse_status(
               capabilities,
               LocalAdapter.reverse_lookup(tenant, occurrence)
             )

    assert :unavailable =
             IncidentSink.project(:local_performance, capabilities, c.missing_sink.previous)

    assert {:linked, ^occurrence} =
             IncidentSink.project(:existing, capabilities, c.missing_sink.previous)
  end

  test "missing sink hides historical occurrence, leaves readable evidence partial", c do
    missing = c.missing_sink
    assert missing.reverse_lookup == IncidentSink.reverse_status(missing.capabilities, :ok)
    refute IncidentSink.available?(nil)
    refute IncidentSink.available?(Policy)

    assert missing.state ==
             IncidentSink.project(c.trigger.link, missing.capabilities, missing.previous)

    assert :off = IncidentSink.project(:off, missing.capabilities, missing.previous)
    assert :removed = IncidentSink.project(:existing, [:existing], :removed)
    assert :unavailable = IncidentSink.project(:existing, [:existing], {:linked, "canary"})
    assert {:ok, grant} = read(c, request(c.b, :incident), c.b)
    assert :ok = TenantGrant.visible(grant, c.active, c.incident.id, c.incident, c.now)
    assert {:ok, :partial} = Ledger.delivery(missing.delivery, :ok, :ok)
  end
end
