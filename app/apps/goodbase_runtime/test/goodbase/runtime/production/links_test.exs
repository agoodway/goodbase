defmodule GoodBase.Runtime.Production.LinksTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, Repo}
  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Audit, Incidents, Links, Policy}
  alias GoodBase.Runtime.Production.Links.Delivery
  alias GoodBase.Runtime.Production.Storage.{Incident, IncidentLink, PolicyPin}
  alias GoodBase.Runtime.ProductionReader

  defmodule Waiting do
    def capabilities(_), do: [:existing, :local_performance]

    def attach(_, %{target: {:existing, failure}}) do
      send(Process.whereis(GoodBase.Runtime.Production.LinksTest), {:failure, failure})
      :pending
    end

    def attach(_, _), do: :failed
    def status(_, _, _), do: :removed
    def reverse_lookup(_, _), do: :not_found
  end

  defmodule WrongReceipt do
    def capabilities(_), do: [:local_performance]
    def attach(_, _), do: {:linked, Ecto.UUID.generate()}
    def status(_, _, _), do: {:linked, Ecto.UUID.generate()}
    def reverse_lookup(_, _), do: :ok
  end

  defmodule Paused do
    def capabilities(_), do: [:local_performance]

    def attach(_, _) do
      send(Process.whereis(GoodBase.Runtime.Production.LinksTest), {:attaching, self()})

      receive do
        :resume -> {:linked, Ecto.UUID.generate()}
      end
    end

    def status(_, _, id), do: {:linked, id}
    def reverse_lookup(_, _), do: :ok
  end

  defmodule Receipt do
    @id "00000000-0000-4000-8003-000000000009"
    def capabilities(_), do: [:local_performance]

    def attach(_, request) do
      send(Process.whereis(GoodBase.Runtime.Production.LinksTest), {:attached, request})
      {:linked, @id}
    end

    def status(_, _, @id), do: {:linked, @id}
    def reverse_lookup(_, id), do: if(id == @id, do: :ok, else: :not_found)
  end

  setup do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    Process.register(self(), __MODULE__)
    {f, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    n = System.unique_integer([:positive])
    {:ok, user} = Accounts.register_user(%{email: "link#{n}@example.com"})
    user = user |> User.confirm_changeset() |> Repo.update!()
    {:ok, account} = Accounts.create_account_with_owner(%{name: "Link #{n}"}, user)
    access = ProductionReader.reader(user, account)

    [_, b] = f.policy[:accounts]

    rules =
      Enum.map(b.rules, &%{&1 | action: "members.add"}) ++
        [%{id: "fail", kind: :liveview_exception, link: :existing}]

    other = Repo.insert!(%Account{name: "Other", slug: "other-#{n}"})

    accounts = [
      %{
        id: account.id,
        rules: rules,
        aliases: %{{"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add"},
        capture_units: ["members.add"]
      },
      %{id: other.id, rules: rules}
    ]

    {:ok, policy} =
      Policy.parse(Keyword.merge(f.policy, deployment: Ecto.UUID.generate(), accounts: accounts))

    pin = Policy.pin(policy)
    Repo.insert!(struct!(PolicyPin, pin))

    sources = %{
      pin: fn -> Repo.one(PolicyPin.binding_for(pin.deployment)) end,
      ledger_ready: &Audit.ready/0
    }

    lease = start_supervised!({Lease, policy: policy, sources: sources})
    tenant = %{deployment: pin.deployment, account_id: account.id}

    event =
      Map.merge(
        f.terminal,
        Map.merge(tenant, %{
          action: "members.add",
          epoch: "ep_00000000000000000000000000000001",
          root_id: Context.id("root_"),
          runtime_id: f.trigger.runtime_id,
          release_id: "release",
          observation_id: f.trigger.observation_id,
          event_id: f.trigger.trigger_event_id,
          seq: 3,
          mono_us: 12_000_000
        })
      )

    %{
      tenant: tenant,
      other: %{tenant | account_id: other.id},
      event: event,
      sources: sources,
      access: access,
      conn: access.conn,
      pin: pin,
      policy: policy,
      lease: lease,
      limits: Policy.limits(policy),
      sink: Waiting
    }
  end

  defp boot(c, sink) do
    start_supervised!({Links, policy: c.policy, lease: c.lease, sink: sink})
  end

  defp seal(c, modes, age \\ 0, phase \\ :stop) do
    stamp = DateTime.add(DateTime.utc_now(), -age)
    event = %{c.event | triggered_at: stamp, phase: phase}

    ctx =
      Incidents.new(c.policy, event.runtime_id, c.sources, &Audit.transitions/1,
        capabilities: %{event.account_id => modes},
        clock: fn -> stamp end
      )

    cut = %{
      events: [event],
      revision: Context.id("rev_"),
      from_us: event.mono_us,
      through_us: event.mono_us,
      ended?: false,
      db: :complete,
      liveview: :complete,
      gaps: []
    }

    assert {:ok, %{id: id}} = Incidents.reserve(ctx, event)
    assert {:ok, %{state: :sealed}} = Incidents.seal(ctx, id, event, cut)
    id
  end

  defp link(id), do: Repo.get!(IncidentLink, id)

  test "only pending work is eligible, even after an adapter becomes available", c do
    boot(c, nil)
    assert :unavailable = Links.capabilities(c.tenant)
    id = seal(c, Links.capabilities(c.tenant))
    assert :unsupported = Links.reverse_lookup(c.tenant, Ecto.UUID.generate())
    stop_supervised!(Links)
    Delivery.scan(c)
    assert %{attempts: 0, state: :unavailable} = link(id)
  end

  test "missing exact mapping retries from seal then becomes unmatched", c do
    id = seal(c, [:existing], 21, :exception)

    failure =
      Map.take(c.event, [:runtime_id, :epoch, :root_id])
      |> Map.put(:trigger_event_id, c.event.event_id)

    sealed = link(id).due_at

    for {delay, n} <- Enum.with_index([1, 5, 20], 1) do
      Delivery.scan(c)
      assert_receive {:failure, ^failure}
      assert %{attempts: ^n, state: :pending, due_at: due} = link(id)
      assert DateTime.diff(due, sealed) == delay
    end

    Delivery.scan(c)
    assert %{state: :unmatched, attempts: 4, due_at: nil} = link(id)
  end

  test "transient rollbacks exhaust the bounded attempt budget", c do
    id = seal(c, [:local_performance], 21)
    for _ <- 1..5, do: Delivery.scan(c)
    assert %{state: :failed, attempts: 4} = link(id)
  end

  test "a different receipt cannot be committed, displayed or reversed", c do
    id = seal(c, [:local_performance])
    Delivery.scan(%{c | sink: WrongReceipt})
    assert %{state: :pending, attempts: 1, external_id: nil} = link(id)
    occurrence = Ecto.UUID.generate()

    Repo.update_all(from(l in IncidentLink, where: l.incident_id == ^id),
      set: [state: :linked, external_id: occurrence, due_at: nil]
    )

    boot(c, WrongReceipt)
    assert :unavailable = Links.status(c.tenant, id)
    assert :not_found = Links.reverse_lookup(c.tenant, occurrence)
  end

  test "an incident with invite detail links both ways without sharing the detail", c do
    event = Map.put(c.event, :detail, %{"status" => "ambiguous"})
    id = seal(%{c | event: event}, [:local_performance])

    assert %{projection: "prod-operation-v1", evidence: %{"operation" => _}} =
             Repo.get!(Incident, id)

    Delivery.scan(%{c | sink: Receipt})
    assert_receive {:attached, request}

    assert %{incident_id: ^id, target: {:local_performance, "members.add"}} = request
    assert Enum.sort(Map.keys(request)) == [:incident_id, :rule_id, :target, :triggered_at]
    assert %{state: :linked, external_id: occurrence} = link(id)

    boot(c, Receipt)
    assert {:linked, ^occurrence} = Links.status(c.tenant, id)
    assert :ok = Links.reverse_lookup(c.tenant, occurrence)
    assert :not_found = Links.reverse_lookup(c.other, occurrence)
  end

  test "expiry hides both directions even with a live receipt", c do
    id = seal(c, [:local_performance], 86_401)
    occurrence = Ecto.UUID.generate()

    Repo.update_all(from(l in IncidentLink, where: l.incident_id == ^id),
      set: [state: :linked, external_id: occurrence, due_at: nil]
    )

    boot(c, Paused)
    assert :unavailable = Links.status(c.tenant, id)
    assert :not_found = Links.reverse_lookup(c.tenant, occurrence)
  end

  test "lease loss inside the sink rolls back even a verified receipt", c do
    id = seal(c, [:local_performance])
    scan = Task.async(fn -> Delivery.scan(%{c | sink: Paused}) end)
    assert_receive {:attaching, pid}, 400
    stop_supervised!(Lease)
    send(pid, :resume)
    assert :ok = Task.await(scan)
    assert %{state: :pending, attempts: 0, external_id: nil} = link(id)
  end

  test "a dormant scanner never starts late delivery", c do
    id = seal(c, [:existing], 31, :exception)
    Delivery.scan(c)
    assert %{state: :failed, attempts: 0} = link(id)
    refute_received {:failure, _}
  end

  test "disabled pin, suspended account and lost lease prevent attachment", c do
    id = seal(c, [:existing], 0, :exception)
    pin = from(p in PolicyPin, where: p.deployment == ^c.pin.deployment)
    account = from(a in Account, where: a.id == ^c.tenant.account_id)
    Repo.update_all(pin, set: [enabled: false])
    Delivery.scan(c)
    Repo.update_all(pin, set: [enabled: true])
    Repo.update_all(account, set: [status: :suspended])
    Delivery.scan(c)
    Repo.update_all(account, set: [status: :active])
    stop_supervised!(Lease)
    Delivery.scan(c)
    assert %{attempts: 0, state: :pending} = link(id)
    refute_received {:failure, _}
  end

  if Code.ensure_loaded?(Module.concat(["GoodBase", "Issues", "IncidentLinkFixture"])) do
    alias GoodBase.Runtime.Production.Access.Gate
    alias GoodBase.Runtime.Production.IncidentService.Reader
    alias GoodBase.Runtime.Production.Storage.AccessEvent

    describe "local sink" do
      setup do
        fixture = Module.concat(["GoodBase", "Issues", "IncidentLinkFixture"])
        local = fixture.local()
        # Direct Delivery.scan calls bypass Links.init, which loads the optional adapter.
        Code.ensure_loaded!(local.sink)
        local
      end

      test "the local sink cannot attach an exception without a trusted provider", c do
        id = seal(c, [:existing], 0, :exception)
        Delivery.scan(c)
        assert %{state: :unavailable, attempts: 1} = link(id)
        assert [] = c.ids.(c.tenant.account_id)
      end

      test "startup recovers a lost wake once and hides deleted and unavailable targets", c do
        id = seal(c, [:local_performance])
        boot(c, c.sink)
        assert [:local_performance] = Links.capabilities(c.tenant)
        assert {:linked, occurrence} = await_link(c, id, 100)
        assert :ok = Links.reverse_lookup(c.tenant, occurrence)
        assert :not_found = Links.reverse_lookup(c.other, occurrence)
        assert :unavailable = Links.status(c.other, id)
        assert :not_found = Links.reverse_lookup(c.tenant, Ecto.UUID.generate())
        stop_supervised!(Links)
        Delivery.scan(c)
        assert [^occurrence] = c.ids.(c.tenant.account_id)

        assert Repo.exists?(
                 from(e in AccessEvent, where: e.incident_id == ^id and e.disposition == :linked)
               )

        boot(c, nil)
        assert :unavailable = Links.status(c.tenant, id)
        assert :unsupported = Links.reverse_lookup(c.tenant, occurrence)
        stop_supervised!(Links)
        boot(c, c.sink)
        c.remove.(occurrence)
        assert :removed = Links.status(c.tenant, id)
        assert :not_found = Links.reverse_lookup(c.tenant, occurrence)
        Delivery.scan(c)
        assert [] = c.ids.(c.tenant.account_id)
      end

      @tag capture_log: true
      test "a rejected attachment audit rolls the local occurrence and link back", c do
        id = seal(c, [:local_performance])

        Repo.query!(
          "ALTER TABLE runtime_access_events ADD CONSTRAINT reject_link CHECK (disposition <> 'linked') NOT VALID"
        )

        Delivery.scan(c)
        assert [] = c.ids.(c.tenant.account_id)
        assert %{state: :pending, attempts: 0, external_id: nil} = link(id)
        Repo.query!("ALTER TABLE runtime_access_events DROP CONSTRAINT reject_link")
        Delivery.scan(c)
        assert %{state: :linked, external_id: occurrence} = link(id)
        assert [^occurrence] = c.ids.(c.tenant.account_id)
      end

      test "reverse projection cannot leave the gate after key revocation", c do
        boot(c, c.sink)
        id = seal(c, Links.capabilities(c.tenant))
        Links.wake(c.pin.deployment)
        assert {:linked, occurrence} = await_link(c, id, 100)

        request = %{
          deployment: c.pin.deployment,
          operation: :incidents,
          reason: :investigation,
          runtime_id: nil
        }

        sources =
          Map.merge(c.sources, %{ledger: Audit.ledger(:incidents), now: &DateTime.utc_now/0})

        state = %{
          ctx: c,
          links: Links,
          suppression: %{},
          since: DateTime.utc_now(),
          key: :crypto.strong_rand_bytes(32)
        }

        work = fn grant ->
          {:ok, page} = Reader.read(state, grant, %{"occurrence" => occurrence})
          send(self(), {:projected, page.data["incidents"]})
          :ok = ProductionReader.revoke(c.access)
          {:ok, :complete, page}
        end

        assert {:error, :forbidden} = Gate.read(c.policy, c.conn, request, sources, work)
        assert_received {:projected, [%{"incident_id" => ^id}]}
      end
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
