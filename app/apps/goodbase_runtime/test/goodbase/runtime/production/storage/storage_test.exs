defmodule GoodBase.Runtime.Production.StorageTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Release, Repo}
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.{Ledger, Policy, TenantGrant}

  alias GoodBase.Runtime.Observation.Emitter.Context

  alias GoodBase.Runtime.Production.Storage.{
    AccessEvent,
    Incident,
    IncidentLink,
    NodeRegistration,
    PolicyPin,
    Quota
  }

  setup_all do
    {scenario, []} =
      Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)

    {:ok, policy} = Policy.parse(scenario.policy)
    [a, b] = scenario.principals
    Map.merge(scenario, %{policy: policy, pin: Policy.pin(policy), a: a, b: b})
  end

  setup do
    :ok = Sandbox.checkout(Repo)
    [[now]] = Repo.query!("SELECT statement_timestamp() AT TIME ZONE 'UTC'").rows
    %{db_now: DateTime.from_naive!(now, "Etc/UTC")}
  end

  test "release discovers Runtime and its retention indexes on the shared repo" do
    path = Application.app_dir(:goodbase_runtime, "priv/repo/migrations")
    assert path in Release.migration_paths(Repo)
    versions = Ecto.Migrator.migrated_versions(Repo)

    for file <- File.ls!(path), String.ends_with?(file, ".exs") do
      {version, _} = Integer.parse(file)
      assert version in versions
    end

    indexes =
      Repo.query!("SELECT indexname FROM pg_indexes WHERE schemaname = current_schema()").rows

    for name <- ~w(runtime_nodes_expires_at_index runtime_quotas_expires_at_index
                   runtime_sealed_page runtime_incidents_expires_at_index
                   runtime_incidents_pending_until_index runtime_incident_links_due_at_index
                   runtime_reverse_link accounts_inactive_index) do
      assert [name] in indexes
    end
  end

  test "pin round-trips to the exact active map and disabling blocks the grant", c do
    query = PolicyPin.binding_for(c.pin.deployment)
    assert is_nil(Repo.one(query))
    pin = Repo.insert!(struct!(PolicyPin, c.pin))
    assert Repo.one!(query) == c.pin
    assert {:ok, _} = Policy.account(c.policy, Repo.one!(query), c.b.account_id)
    Repo.update!(Ecto.Changeset.change(pin, enabled: false))
    assert :error = Policy.account(c.policy, Repo.one!(query), c.b.account_id)
    reject_insert(%{pin | deployment: "other", digest: "invalid"})
  end

  test "registration is one row per boot, scoped to deployment, policy, version and live boot",
       c do
    node = %NodeRegistration{
      deployment: c.pin.deployment,
      generation: c.pin.generation,
      digest: c.pin.digest,
      runtime_id: c.trigger.runtime_id,
      release_id: "release-v1",
      last_seen_at: c.db_now,
      expires_at: DateTime.add(c.db_now, 15)
    }

    Repo.insert!(node)
    Repo.insert!(%{node | deployment: "other", release_id: "other"})

    Repo.insert!(%{
      node
      | runtime_id: hd(c.observations).runtime_id,
        last_seen_at: DateTime.add(c.db_now, -15),
        expires_at: c.db_now
    })

    assert [%{release_id: "release-v1"}] = Repo.all(NodeRegistration.live(c.pin))
    assert [] = Repo.all(NodeRegistration.live(%{c.pin | generation: 8}))
    reject_insert(%{node | deployment: "other2", expires_at: DateTime.add(c.db_now, 16)})
  end

  test "deployment, account and per-grant budgets lock distinct rows and cannot duplicate", c do
    shared = %Quota{deployment: c.pin.deployment, metric: :storage, bytes: 49_152, count: 1}
    account = %{shared | account_id: c.b.account_id}

    reads = %{
      account
      | metric: :reads,
        bytes: 0,
        window_start: c.db_now,
        expires_at: DateTime.add(c.db_now, 60)
    }

    reader = %{reads | grant_id: c.b.grant_id}
    cooldown = %{reads | metric: :cooldown, rule_id: c.trigger.rule_id}

    for quota <- [shared, account, reads, reader, cooldown] do
      Repo.insert!(quota)
      reject_insert(quota)
    end

    Repo.insert!(%{account | account_id: c.a.account_id})
    Repo.insert!(%{account | deployment: "other"})
    assert Repo.aggregate(Quota.deployment(c.pin.deployment), :count) == 1
    assert Repo.aggregate(Quota.scoped(c.trigger), :count) == 4
    reject_insert(%{reader | account_id: nil})
    reject_insert(%{shared | deployment: "other", bytes: -1})
  end

  test "duplicate claims, unsettled bytes, invalid expiry and mutable seals are rejected", c do
    claim = claim(c)
    pending = Repo.insert!(claim)
    assert [] = Repo.all(Incident.visible(c.trigger))
    reject_insert(%{claim | id: c.hidden.unknown})

    reject_insert(%{
      claim
      | id: c.hidden.unknown,
        deployment: "other",
        expires_at: DateTime.add(claim.expires_at, 1)
    })

    reject_insert(%{claim | id: c.hidden.unknown, deployment: "other", reserved_bytes: 49_153})

    reject_insert(%{
      claim
      | id: c.hidden.unknown,
        deployment: "other",
        pending_until: DateTime.add(c.db_now, 16)
    })

    reject_change(pending, encoded_bytes: 2, evidence: %{})

    reject_change(pending,
      state: :sealed,
      sealed_at: c.db_now,
      encoded_bytes: 1,
      evidence: %{},
      pending_until: nil,
      reserved_bytes: nil
    )

    sealed = seal(pending)
    assert Repo.one!(Incident.visible(c.trigger)).evidence == %{"events" => []}
    reject_change(sealed, evidence: %{"events" => [1]}, encoded_bytes: 14)
    reject_change(sealed, expires_at: DateTime.add(c.db_now, 30))
  end

  test "an abandoned claim releases the reservation but preserves deduplication", c do
    pending = Repo.insert!(claim(c))
    changes = [state: :abandoned, reserved_bytes: nil, pending_until: nil]
    reject_change(pending, Keyword.put(changes, :account_id, c.a.account_id))
    abandoned = Repo.update!(Ecto.Changeset.change(pending, changes))
    assert [] = Repo.all(Incident.visible(c.trigger))
    reject_insert(%{claim(c) | id: c.hidden.unknown})

    reject_change(abandoned,
      state: :pending,
      reserved_bytes: 100,
      pending_until: pending.pending_until
    )
  end

  test "stored origin and expiry pass unchanged to the final grant check", c do
    request =
      TenantGrant.bind(
        %{
          deployment: c.pin.deployment,
          operation: :incident,
          reason: :incident,
          runtime_id: nil
        },
        c.b
      )

    {:ok, grant} = TenantGrant.read(c.policy, c.pin, request, c.b, c.now)
    row = claim(c, c.terminal.triggered_at) |> Repo.insert!() |> seal()
    stored = Repo.get!(Incident.scoped(c.trigger), row.id)
    assert Map.take(stored, Map.keys(c.incident)) == c.incident
    assert :ok = TenantGrant.visible(grant, c.pin, row.id, stored, c.now)
    reject_insert(%{stored | id: c.hidden.unknown, deployment: "other"})
  end

  test "the same trigger in other scopes is independent and expiry hides a retained row", c do
    original = claim(c)
    foreign = %{original | id: c.hidden.unknown, account_id: c.a.account_id}
    other = %{original | id: "inc_" <> String.duplicate("3", 32), deployment: "other"}
    for claim <- [original, foreign, other], do: seal(Repo.insert!(claim))
    assert [%{id: id}] = Repo.all(Incident.visible(c.trigger))
    assert id == c.incident.id
    assert Repo.get(Incident.visible(c.trigger), foreign.id) == nil
    assert Repo.get(Incident.visible(c.trigger), other.id) == nil

    expired =
      claim(c, DateTime.add(c.db_now, -86_400))
      |> Map.merge(%{id: "inc_" <> String.duplicate("4", 32), rule_id: "previous"})
      |> Repo.insert!()
      |> seal()

    assert Repo.get(Incident.scoped(c.trigger), expired.id)
    refute Repo.get(Incident.visible(c.trigger), expired.id)
  end

  test "links require a sealed parent in the same scope and cascade only with that parent", c do
    pending = Repo.insert!(claim(c))
    {:linked, occurrence} = c.missing_sink.previous

    link = %IncidentLink{
      deployment: pending.deployment,
      account_id: pending.account_id,
      incident_id: pending.id,
      sink: "local",
      state: :linked,
      external_id: occurrence
    }

    reject_insert(link)
    sealed = seal(pending)
    reject_insert(%{link | deployment: "other"})
    reject_insert(%{link | account_id: c.a.account_id})
    Repo.insert!(link)
    reject_insert(link)
    assert [^sealed] = Repo.all(IncidentLink.reverse(c.trigger, "local", occurrence))

    assert [] =
             Repo.all(
               IncidentLink.reverse(
                 %{c.trigger | account_id: c.a.account_id},
                 "local",
                 occurrence
               )
             )

    assert [] =
             Repo.all(
               IncidentLink.reverse(%{c.trigger | deployment: "other"}, "local", occurrence)
             )

    Repo.delete!(sealed)
    refute Repo.get(IncidentLink, sealed.id)
  end

  test "the projection is immutable and only supported ones are visible in either direction", c do
    pending = Repo.insert!(%{claim(c) | projection: "prod-operation-v1"})

    reject_change(pending,
      state: :abandoned,
      reserved_bytes: nil,
      pending_until: nil,
      projection: "prod-v1"
    )

    invite = seal(pending)
    reject_change(invite, projection: "prod-v1")

    unknown =
      %{claim(c) | id: c.hidden.unknown, rule_id: "unknown", projection: "prod-v2"}
      |> Repo.insert!()
      |> seal()

    assert [^invite] = Repo.all(Incident.visible(c.trigger))
    assert Repo.get(Incident.scoped(c.trigger), unknown.id)

    for {row, visible} <- [{invite, [invite]}, {unknown, []}] do
      occurrence = Ecto.UUID.generate()

      Repo.insert!(%IncidentLink{
        deployment: row.deployment,
        account_id: row.account_id,
        incident_id: row.id,
        sink: "local",
        state: :linked,
        external_id: occurrence
      })

      assert Repo.all(IncidentLink.reverse(c.trigger, "local", occurrence)) == visible
    end
  end

  test "daily append-only audit accepts the closed pre-auth shape and excludes metadata", c do
    event = %{c.pre_auth | at: Ecto.Type.cast!(:utc_datetime_usec, c.pre_auth.at)}
    Repo.query!("SELECT runtime_access_partition($1)", [DateTime.to_date(event.at)])
    {:ok, attempt} = Ledger.pre_auth(event.request_id, event.operation, event.at, :attempt)
    Repo.insert!(struct!(AccessEvent, attempt))
    row = Repo.insert!(struct!(AccessEvent, event))
    assert Repo.aggregate(AccessEvent, :count) == 2

    reject_insert(%{
      row
      | request_id: "req_" <> String.duplicate("2", 32),
        account_id: c.b.account_id
    })

    reject_change(row, reason: :forbidden)
    assert_raise Ecto.ConstraintError, fn -> Repo.delete!(row, mode: :savepoint) end
  end

  test "ledger distinguishes verified readers from system transitions", c do
    Repo.query!("SELECT runtime_access_partition($1)", [DateTime.to_date(c.db_now)])

    reader = %AccessEvent{
      at: c.db_now,
      request_id: c.pre_auth.request_id,
      operation: :incident,
      disposition: :partial,
      actor: :agent,
      purpose: :investigation,
      generation: c.pin.generation,
      deployment: c.pin.deployment,
      account_id: c.b.account_id,
      user_id: c.b.user_id,
      grant_id: c.b.grant_id,
      incident_id: c.incident.id,
      gap_codes: ["event_limit"],
      bytes: 512
    }

    reject_insert(%{reader | user_id: nil})
    reject_insert(%{reader | grant_id: nil})
    Repo.insert!(reader)
    Repo.insert!(%{reader | request_id: Context.id("req_"), actor: :human, grant_id: nil})

    login = %{
      reader
      | request_id: Context.id("req_"),
        actor: :human,
        operation: :login_approved,
        disposition: :complete,
        purpose: nil,
        incident_id: nil,
        gap_codes: nil,
        bytes: nil
    }

    for bad <- [%{user_id: nil}, %{grant_id: nil}, %{account_id: nil}, %{actor: :agent}],
        do: reject_insert(Map.merge(login, bad))

    reject_insert(%{login | purpose: :investigation})
    reject_insert(%{login | disposition: :partial})
    Repo.insert!(login)
    Repo.insert!(%{login | request_id: Context.id("req_"), operation: :login_revoked})

    system = %{
      reader
      | actor: :system,
        operation: :sealed,
        disposition: :complete,
        rule_id: c.trigger.rule_id,
        user_id: nil,
        grant_id: nil,
        purpose: nil
    }

    reject_insert(%{system | account_id: nil})
    Repo.insert!(system)
    Repo.insert!(%{system | operation: :attachment, disposition: :unavailable})
  end

  test "the ledger accepts operation examples only as a read, on every partition", c do
    [[today, unvalidated]] =
      Repo.query!("""
      SELECT (now() AT TIME ZONE 'UTC')::date,
             (SELECT count(*) FROM pg_constraint WHERE NOT convalidated AND conname IN
               ('runtime_event_outcome', 'runtime_ingress_denials_operation_check'))
      """).rows

    assert unvalidated == 0

    for {offset, id} <- [{0, "4"}, {40, "5"}] do
      day = Date.add(today, offset)
      Repo.query!("SELECT runtime_access_partition($1)", [day])

      attempt = %AccessEvent{
        at: DateTime.new!(day, ~T[12:00:00.000000]),
        request_id: "req_" <> String.duplicate(id, 32),
        operation: :operation_examples,
        disposition: :attempt
      }

      Repo.insert!(attempt)

      reject_insert(%{
        attempt
        | disposition: :complete,
          actor: :system,
          deployment: c.pin.deployment,
          generation: c.pin.generation,
          account_id: c.b.account_id,
          rule_id: c.trigger.rule_id
      })
    end
  end

  defp claim(c), do: claim(c, c.db_now)

  defp claim(c, at) do
    struct!(Incident, c.trigger)
    |> Map.merge(%{
      id: c.incident.id,
      generation: c.pin.generation,
      action: c.terminal.action,
      release_id: "release-v1",
      epoch: String.duplicate("0", 31) <> "1",
      root_id: "root_" <> String.duplicate("1", 32),
      triggered_at: at,
      expires_at: DateTime.add(at, 86_400),
      reserved_at: at,
      pending_until: DateTime.add(at, 15),
      reserved_bytes: 49_152
    })
  end

  defp seal(pending) do
    evidence = %{"events" => []}

    pending
    |> Ecto.Changeset.change(
      state: :sealed,
      sealed_at: pending.reserved_at,
      reserved_bytes: nil,
      pending_until: nil,
      evidence: evidence,
      encoded_bytes: byte_size(Jason.encode!(evidence))
    )
    |> Repo.update!()
  end

  defp reject_insert(row) do
    assert_raise Ecto.ConstraintError, fn -> Repo.insert!(row, mode: :savepoint) end
  end

  defp reject_change(row, changes) do
    assert_raise Ecto.ConstraintError, fn ->
      Repo.update!(Ecto.Changeset.change(row, changes), mode: :savepoint)
    end
  end
end
