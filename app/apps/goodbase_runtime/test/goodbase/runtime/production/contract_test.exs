defmodule GoodBase.Runtime.Production.ContractTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.IncidentSink
  alias GoodBase.Runtime.Production.{Ledger, Policy, TenantGrant}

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
          Keyword.put(all, :accounts, :any),
          Keyword.put(all, :accounts, [:all]),
          all ++ [id: x]
        ] do
      assert {:error, :invalid_policy} = Policy.parse(invalid)
    end

    for key <- [rules: [], aliases: %{}] do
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

    for op <- [:incidents, :incident],
        do: assert({:ok, %{actor: :human}} = read(c, request(page, op), page))

    assert {:error, :forbidden} = read(c, request(page, :nodes), page)

    for op <- [:observations, :observation],
        do: assert({:error, :forbidden} = read(c, request(page, op, c.first.runtime_id), page))

    for borrowed <- [%{grant_id: c.a.grant_id}, %{grant_generation: 1}, %{scopes: ["api:read"]}] do
      changed = Map.merge(page, borrowed)
      assert {:error, :forbidden} = read(c, request(changed, :incident), changed)
    end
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
