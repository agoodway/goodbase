defmodule GoodBase.Runtime.Production.IncidentServiceExamplesTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Repo
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.Audit.Event
  alias GoodBase.Runtime.Production.IncidentService.Reader
  alias GoodBase.Runtime.Production.{Operator, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.Storage.Incident

  setup tags do
    :ok = Sandbox.checkout(Repo)
    {f, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    now = DateTime.utc_now()

    accounts =
      for account <- f.policy[:accounts] do
        Map.merge(account, %{
          aliases: %{
            {"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add",
            {"GoodBaseWeb.AccountUsersLive", "delete"} => "members.remove"
          },
          capture_units: ["members.add", "members.remove"]
        })
      end

    {:ok, policy} =
      Policy.parse(
        Keyword.merge(f.policy, accounts: accounts, limits: Map.get(tags, :limits, %{}))
      )

    pin = Policy.pin(policy)

    grants =
      for principal <- f.principals, op <- [:operation_examples, :incidents] do
        until = DateTime.add(now, 600)
        window = %{issued_at: DateTime.add(now, -60), until: until}
        principal = %{principal | expires_at: until, window: window}

        request = %{
          deployment: pin.deployment,
          operation: op,
          reason: :investigation,
          runtime_id: nil
        }

        bound = TenantGrant.bind(request, principal)
        {:ok, grant} = TenantGrant.read(policy, pin, bound, principal, now)
        grant
      end

    [foreign, _, grant, incidents] = grants

    ctx = %{
      policy: policy,
      pin: pin,
      limits: Policy.limits(policy),
      sources: %{pin: fn -> pin end}
    }

    # A whole minute, safely sealed before now.
    to = DateTime.add(%{DateTime.truncate(now, :second) | second: 0}, -600)

    %{
      state: %{
        ctx: ctx,
        key: :crypto.strong_rand_bytes(32),
        links: nil,
        suppression: %{},
        operation_drops: %{},
        since: now
      },
      pin: pin,
      options: Keyword.put(f.policy, :accounts, accounts),
      grant: grant,
      foreign: foreign,
      incidents: incidents,
      to: to,
      at: DateTime.add(to, -30)
    }
  end

  test "each tenant finds only its own examples, in the closed shape", c do
    mine = store(c)
    theirs = store(c, account_id: c.foreign.binding.account_id)
    store(c, deployment: "other")

    assert {:ok, reply} = search(c)

    assert reply.data == %{
             "requested" => [iso(DateTime.add(c.to, -120)), iso(c.to)],
             "searchable" => [iso(DateTime.add(c.to, -120)), iso(c.to)],
             "examples" => [
               %{
                 "incident_id" => mine.id,
                 "release_id" => "release-1",
                 "action" => "members.add",
                 "duration_us" => 1_000_000,
                 "operation" => mine.evidence["operation"]
               }
             ]
           }

    assert codes(reply) == ["sampling"]
    assert reply.coverage["scope"] == "production_incident"
    refute reply.coverage["complete"]
    assert reply.coverage["requested"] == reply.data["requested"]
    assert reply.omitted == ~w(sql params assigns)
    assert reply.next_cursor == nil
    summary = Map.put(reply.summary, :bytes, 1000)
    assert %{gap_codes: ["sampling"]} = Event.summary(:operation_examples, summary)

    assert {:ok, other} = Reader.read(c.state, c.foreign, args(c))
    assert ids(other) == [theirs.id]
  end

  test "another operation or revision is neither an example nor a gap", c do
    mine = store(c)
    store(c, name: "orders.checkout", action: "checkout")
    store(c, revision: 2)

    assert {:ok, reply} = search(c)
    assert ids(reply) == [mine.id]
    assert codes(reply) == ["sampling"]
  end

  test "a search of one operation, outcome or build never includes another's", c do
    added = store(c)
    refused = store(c, outcome: "rejected", completed_at: DateTime.add(c.at, -1))
    built = store(c, build: "build-43", completed_at: DateTime.add(c.at, -2))
    removed = store(c, name: "members.remove", action: "members.remove")

    found = fn extra, dropped ->
      assert {:ok, reply} =
               Reader.read(c.state, c.grant, c |> args(extra) |> Map.drop(dropped))

      assert codes(reply) == ["sampling"]
      ids(reply)
    end

    assert found.(%{}, []) == [added.id, refused.id]
    assert found.(%{}, ["build"]) == [added.id, refused.id, built.id]
    assert found.(%{"outcome" => "rejected"}, ["build"]) == [refused.id]
    assert found.(%{"outcome" => "exception"}, ["build"]) == []
    assert found.(%{"operation" => "members.remove"}, []) == [removed.id]
    assert found.(%{"operation" => "orders.checkout"}, ["build"]) == []
  end

  test "an untimed or pending event of another captured unit is not a gap", c do
    store(c, invite: %{"status" => "ambiguous"}, action: "members.remove")
    store(c, projection: "prod-v1", invite: nil, action: "members.remove")
    store(c, state: :pending, action: "members.remove")
    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling"]

    remove = %{"operation" => "members.remove"}
    assert {:ok, reply} = Reader.read(c.state, c.grant, args(c, remove))
    assert codes(reply) == ["sampling", "source_absent", "incomplete"]

    # Another policy generation may have named its events differently.
    store(c, state: :pending, action: "members.remove", generation: c.pin.generation - 1)
    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling", "incomplete"]
  end

  test "the window includes its first instant and excludes its last", c do
    from = DateTime.add(c.to, -120)
    first = store(c, completed_at: from)
    last = store(c, completed_at: DateTime.add(c.to, -1, :microsecond))
    store(c, completed_at: DateTime.add(from, -1, :microsecond))
    store(c, completed_at: c.to)

    assert {:ok, reply} = search(c)
    assert ids(reply) == [last.id, first.id]
  end

  test "an operation belongs to the minute it completed in, not the callback's", c do
    boundary = DateTime.add(c.to, -60)
    completed = DateTime.add(boundary, -200, :millisecond)

    row =
      store(c, completed_at: completed, triggered_at: DateTime.add(completed, 500, :millisecond))

    before = args(c, %{"from" => iso(DateTime.add(c.to, -120)), "to" => iso(boundary)})
    later = args(c, %{"from" => iso(boundary)})
    assert {:ok, reply} = Reader.read(c.state, c.grant, before)
    assert ids(reply) == [row.id]
    assert {:ok, %{data: %{"examples" => []}}} = Reader.read(c.state, c.grant, later)
  end

  test "a build matches across releases, and a release never selects a build", c do
    one = store(c, release_id: "release-1", completed_at: DateTime.add(c.at, 1))
    two = store(c, release_id: "release-2")
    store(c, release_id: "build-42", build: "build-43")
    store(c, release_id: "release-1", build: "BUILD-42")

    assert {:ok, reply} = search(c)
    assert ids(reply) == [one.id, two.id]
    assert Enum.map(reply.data["examples"], & &1["release_id"]) == ~w(release-1 release-2)
  end

  test "expired incidents are hidden before maintenance purges them", c do
    row = store(c, expires_at: DateTime.add(c.at, 60))
    assert {:ok, %{data: %{"examples" => []}}} = search(c)
    assert Repo.get(Incident, row.id)
  end

  @tag limits: %{retention_seconds: 3600}
  test "a window is clipped to configured retention and never widened", c do
    recent = store(c)
    store(c, completed_at: DateTime.add(c.to, -3600))
    from = iso(DateTime.add(c.to, -7200))

    assert {:ok, reply} = search(c, %{"from" => from})
    assert ids(reply) == [recent.id]
    assert reply.data["requested"] == [from, iso(c.to)]
    {:ok, as_of, 0} = DateTime.from_iso8601(reply.as_of)
    assert reply.data["searchable"] == [iso(DateTime.add(as_of, -3600)), iso(c.to)]
    assert "expired" in codes(reply)

    past = iso(DateTime.add(c.to, -3600))
    assert {:ok, reply} = search(c, %{"from" => from, "to" => past})
    assert reply.data["searchable"] == nil
    assert reply.data["examples"] == []
    assert codes(reply) == ["sampling", "expired"]
  end

  test "pages order by completion then ID and keep the first page's snapshot", c do
    [low, high] = Enum.sort([Context.id("inc_"), Context.id("inc_")])
    store(c, id: low)
    store(c, id: high)
    newest = store(c, completed_at: DateTime.add(c.at, 1))

    assert {:ok, first} = search(c, %{"limit" => 1})
    assert ids(first) == [newest.id]
    {:ok, as_of, 0} = DateTime.from_iso8601(first.as_of)

    late =
      store(c,
        completed_at: DateTime.add(c.at, -1),
        reserved_at: DateTime.add(as_of, 1, :microsecond),
        sealed_at: DateTime.add(as_of, 2, :microsecond)
      )

    assert {:ok, second} = search(c, %{"limit" => 1, "cursor" => first.next_cursor})
    assert ids(second) == [high]
    assert {:ok, third} = search(c, %{"limit" => 1, "cursor" => second.next_cursor})
    assert ids(third) == [low]
    assert third.next_cursor == nil
    assert Enum.uniq(Enum.map([first, second, third], & &1.as_of)) == [first.as_of]
    assert codes(third) == ["sampling"]

    wait_past(late.sealed_at)
    assert {:ok, fresh} = search(c)
    assert ids(fresh) == [newest.id, high, low, late.id]
  end

  test "a snapshot that lost or gained rows between pages reports the gap", c do
    store(c)
    gone = store(c, completed_at: DateTime.add(c.at, -1))
    assert {:ok, first} = search(c, %{"limit" => 1})
    next = %{"limit" => 1, "cursor" => first.next_cursor}

    {:ok, as_of, 0} = DateTime.from_iso8601(first.as_of)
    late = store(c, completed_at: DateTime.add(c.at, -2), sealed_at: as_of)
    assert {:ok, grown} = search(c, next)
    assert ids(grown) == [gone.id]
    assert codes(grown) == ["sampling", "incomplete"]

    for row <- [gone, late], do: Repo.delete!(row)
    assert {:ok, shrunk} = search(c, next)
    assert ids(shrunk) == []
    assert codes(shrunk) == ["sampling", "expired"]
  end

  test "a late commit above the cursor is a gap although no later page can show it", c do
    shown = store(c)
    rest = store(c, completed_at: DateTime.add(c.at, -1))
    {next, as_of} = first_page(c, shown)

    store(c, completed_at: DateTime.add(c.at, 1), sealed_at: as_of, build: "build-43")
    store(c, completed_at: c.to, sealed_at: as_of)
    assert {:ok, reply} = search(c, next)
    assert codes(reply) == ["sampling"]

    late = store(c, completed_at: DateTime.add(c.at, 1), sealed_at: as_of)
    assert {:ok, reply} = search(c, next)
    assert ids(reply) == [rest.id]
    assert codes(reply) == ["sampling", "incomplete"]

    for row <- [late, shown], do: Repo.delete!(row)
    assert {:ok, reply} = search(c, next)
    assert ids(reply) == [rest.id]
    assert codes(reply) == ["sampling", "expired"]
  end

  test "a replacement that keeps the count is both a loss and a late arrival", c do
    for {side, offset} <- [above: 1, below: -2] do
      shown = store(c)
      rest = store(c, completed_at: DateTime.add(c.at, -1))
      {next, as_of} = first_page(c, shown)

      Repo.delete!(if side == :above, do: shown, else: rest)
      late = store(c, completed_at: DateTime.add(c.at, offset), sealed_at: as_of)
      assert {:ok, reply} = search(c, next)
      assert ids(reply) == [if(side == :above, do: rest.id, else: late.id)]
      assert codes(reply) == ["sampling", "expired", "incomplete"]

      for row <- [late, if(side == :above, do: rest, else: shown)], do: Repo.delete!(row)
    end
  end

  test "a loss on one side of the cursor does not hide a late arrival on the other", c do
    shown = store(c)
    gone = for n <- 1..2, do: store(c, completed_at: DateTime.add(c.at, -n))
    {next, as_of} = first_page(c, shown)

    for row <- gone, do: Repo.delete!(row)
    store(c, completed_at: DateTime.add(c.at, 1), sealed_at: as_of)
    assert {:ok, reply} = search(c, next)
    assert ids(reply) == []
    assert codes(reply) == ["sampling", "expired", "incomplete"]
  end

  test "a cursor is bound to its signature, filters, operation and reader", c do
    store(c)
    store(c)
    assert {:ok, %{next_cursor: token}} = search(c, %{"limit" => 1})
    assert is_binary(token)
    next = %{"limit" => 1, "cursor" => token}
    flipped = if String.first(token) == "A", do: "B", else: "A"

    for bad <- [
          %{next | "cursor" => flipped <> String.slice(token, 1..-1//1)},
          %{next | "limit" => 2},
          Map.put(next, "build", "build-43"),
          Map.put(next, "from", iso(DateTime.add(c.to, -60)))
        ] do
      assert {:error, :invalid_request} = search(c, bad)
    end

    assert {:error, :invalid_request} = Reader.read(c.state, c.foreign, args(c, next))
    assert {:error, :invalid_request} = Reader.read(c.state, c.incidents, next)
    assert {:ok, %{next_cursor: list}} = Reader.read(c.state, c.incidents, %{"limit" => 1})
    assert {:error, :invalid_request} = search(c, %{next | "cursor" => list})
    assert {:ok, _} = search(c, next)
  end

  test "revoking the policy or reader ends a search between pages", c do
    store(c)
    store(c)
    assert {:ok, %{next_cursor: token}} = search(c, %{"limit" => 1})
    next = args(c, %{"limit" => 1, "cursor" => token})

    revoked = put_in(c.state, [:ctx, :sources, :pin], fn -> %{c.pin | enabled: false} end)
    assert {:error, :not_found} = Reader.read(revoked, c.grant, next)

    lapsed = %{c.grant | expires_at: DateTime.add(DateTime.utc_now(), -1)}
    assert {:error, :not_found} = Reader.read(c.state, lapsed, next)
  end

  test "legacy, lost and ambiguous evidence is a gap only where it could have completed", c do
    store(c, projection: "prod-v1", invite: nil)
    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling", "source_absent"]

    store(c, invite: nil)
    store(c, invite: %{"status" => "ambiguous"})
    assert {:ok, reply} = search(c)
    assert reply.data["examples"] == []
    assert codes(reply) == ["sampling", "source_absent", "incomplete"]

    earlier = %{
      "from" => iso(DateTime.add(c.to, -240)),
      "to" => iso(DateTime.add(c.to, -120))
    }

    assert {:ok, reply} = search(c, earlier)
    assert codes(reply) == ["sampling"]
  end

  test "missing detail is a gap only when its callback overlaps the half-open window", c do
    from = DateTime.add(c.to, -120)
    second = 1_000_000

    # {callback end, microseconds past that instant, callback duration, gap?}
    cases = [
      {c.to, 500_000, second, true},
      {c.to, 2 * second, second, false},
      {c.to, second - 1, second, true},
      {c.to, second, second, false},
      {c.to, 0, 0, false},
      {c.to, -1, 0, true},
      {from, 0, second, true},
      {from, 0, 0, true},
      {from, -1, second, false},
      # Without a duration the callback could have started at any earlier time.
      {c.to, 2 * second, nil, true},
      {from, 0, nil, true},
      {from, -1, nil, false}
    ]

    for {edge, offset, duration, gap?} <- cases,
        {projection, invite, code} <- [
          {"prod-v1", nil, "source_absent"},
          {"prod-operation-v1", nil, "incomplete"},
          {"prod-operation-v1", %{"status" => "ambiguous"}, "incomplete"}
        ] do
      row =
        store(c,
          completed_at: DateTime.add(edge, offset, :microsecond),
          duration_us: duration,
          projection: projection,
          invite: invite
        )

      assert {:ok, reply} = search(c)
      assert reply.data["examples"] == []

      assert {edge, offset, duration, codes(reply)} ==
               {edge, offset, duration, if(gap?, do: ["sampling", code], else: ["sampling"])}

      Repo.delete!(row)
    end
  end

  test "clock uncertainty is reported for the requested build", c do
    store(c, triggered_at: DateTime.add(c.at, -5), build: "build-43")
    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling"]

    row = store(c, triggered_at: DateTime.add(c.at, -5))
    assert {:ok, reply} = search(c)
    assert ids(reply) == [row.id]
    assert codes(reply) == ["sampling", "clock_uncertainty"]

    Repo.delete!(row)
    store(c, gaps: ["clock_uncertainty"])
    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling", "clock_uncertainty"]
  end

  test "current account suppression alone does not imply lost historical invitations", c do
    state = %{c.state | suppression: %{c.grant.binding.account_id => {2, :cooldown}}}
    assert {:ok, reply} = Reader.read(state, c.grant, args(c))
    assert codes(reply) == ["sampling"]
  end

  test "only the matching policy generation can disprove a legacy alias", c do
    store(c, projection: "prod-v1", invite: nil, action: "settings.save")
    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling"]

    # This policy names no event for an operation it doesn't capture, so any
    # untimed incident could have run it.
    assert {:ok, reply} = search(c, %{"operation" => "orders.refund"})
    assert codes(reply) == ["sampling", "source_absent"]

    store(c,
      projection: "prod-v1",
      invite: nil,
      action: "previous.save",
      generation: c.pin.generation - 1
    )

    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling", "source_absent"]
  end

  test "an expanded policy cannot restore previously expired evidence", c do
    short = Keyword.merge(c.options, policy_version: 5, limits: %{retention_seconds: 3600})
    assert {:ok, :applied} = Operator.provision(short, :absent)
    assert {:ok, :applied} = Operator.provision(Keyword.put(short, :policy_version, 6), 5)
    assert {:ok, :applied} = Operator.provision(c.options, 6)
    assert {:ok, :unchanged} = Operator.provision(c.options, 6)

    assert {:ok, reply} =
             search(c, %{
               "from" => iso(DateTime.add(c.to, -18_000)),
               "to" => iso(DateTime.add(c.to, -17_940))
             })

    assert reply.data["searchable"] == reply.data["requested"]
    assert codes(reply) == ["sampling", "incomplete"]
  end

  test "a rotation without a retention increase preserves coverage", c do
    assert {:ok, :applied} =
             Operator.provision(Keyword.put(c.options, :policy_version, 6), :absent)

    assert {:ok, :applied} = Operator.provision(c.options, 6)
    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling"]
  end

  test "unsealed claims contribute only a scoped incomplete marker", c do
    store(c, state: :pending, account_id: c.foreign.binding.account_id)
    store(c, state: :pending, deployment: "another")
    store(c, state: :pending, projection: "prod-v1")
    store(c, state: :pending, triggered_at: DateTime.add(c.to, -121))
    store(c, state: :pending, expires_at: DateTime.add(c.at, 10))
    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling"]

    pending = store(c, state: :pending)
    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling", "incomplete"]
    assert reply.data["examples"] == []
    refute inspect(reply) =~ pending.id

    pending
    |> Ecto.Changeset.change(state: :abandoned, pending_until: nil, reserved_bytes: nil)
    |> Repo.update!()

    assert {:ok, reply} = search(c)
    assert codes(reply) == ["sampling", "incomplete"]
    assert reply.data["examples"] == []
  end

  test "one malformed stored cut refuses the search, even outside the window", c do
    store(c)
    row = store(c, completed_at: DateTime.add(c.to, -600), extra: %{"note" => "canary"})
    assert {:error, :incompatible_version} = search(c)
    Repo.delete!(row)
    assert {:ok, _} = search(c)
  end

  test "more rows than the account ceiling fail instead of being truncated", c do
    for _ <- 1..50, do: store(c)
    assert {:ok, first} = search(c, %{"limit" => 25})
    assert {:ok, second} = search(c, %{"limit" => 25, "cursor" => first.next_cursor})
    assert length(Enum.uniq(ids(first) ++ ids(second))) == 50
    assert second.next_cursor == nil

    store(c, build: "build-43")
    assert {:error, :store_unavailable} = search(c)
  end

  defp search(c, extra \\ %{}), do: Reader.read(c.state, c.grant, args(c, extra))

  # Read one row and return the next page's arguments with the pinned watermark.
  defp first_page(c, shown) do
    assert {:ok, reply} = search(c, %{"limit" => 1})
    assert ids(reply) == [shown.id]
    {:ok, as_of, 0} = DateTime.from_iso8601(reply.as_of)
    {%{"limit" => 1, "cursor" => reply.next_cursor}, as_of}
  end

  defp args(c, extra \\ %{}) do
    Map.merge(
      %{
        "operation" => "members.invite",
        "revision" => "1",
        "build" => "build-42",
        "from" => iso(DateTime.add(c.to, -120)),
        "to" => iso(c.to)
      },
      extra
    )
  end

  defp ids(reply), do: Enum.map(reply.data["examples"], & &1["incident_id"])
  defp codes(reply), do: Enum.map(reply.coverage["gaps"], & &1["code"])
  defp iso(at), do: DateTime.to_iso8601(at)

  defp wait_past(at) do
    Process.sleep(max(0, DateTime.diff(at, DateTime.utc_now(), :millisecond)) + 5)
  end

  defp usec(%{microsecond: {us, _}} = at), do: %{at | microsecond: {us, 6}}

  defp store(c, opts \\ []) do
    completed = usec(Keyword.get(opts, :completed_at, c.at))
    triggered = usec(Keyword.get(opts, :triggered_at, completed))
    sealed = usec(Keyword.get(opts, :sealed_at, DateTime.add(completed, 5)))
    trigger = Context.id("ev_")
    epoch = Context.id("ep_")
    "ep_" <> hex = epoch

    invite = %{
      "status" => "complete",
      "name" => Keyword.get(opts, :name, "members.invite"),
      "revision" => Keyword.get(opts, :revision, 1),
      "build_id" => Keyword.get(opts, :build, "build-42"),
      "duration_us" => 5,
      "outcome" => Keyword.get(opts, :outcome, "success"),
      "completed_at" => iso(completed)
    }

    invite = Keyword.get(opts, :invite, invite)

    evidence =
      evidence(
        trigger,
        iso(triggered),
        Keyword.get(opts, :gaps, []),
        Keyword.get(opts, :duration_us, 1_000_000)
      )
      |> Map.merge(if(invite, do: %{"operation" => invite}, else: %{}))
      |> Map.merge(Keyword.get(opts, :extra, %{}))

    %Incident{
      id: Keyword.get(opts, :id, Context.id("inc_")),
      deployment: Keyword.get(opts, :deployment, c.pin.deployment),
      account_id: Keyword.get(opts, :account_id, c.grant.binding.account_id),
      generation: Keyword.get(opts, :generation, c.pin.generation),
      runtime_id: Context.id("ri_"),
      release_id: Keyword.get(opts, :release_id, "release-1"),
      epoch: epoch,
      root_id: Context.id("root_"),
      rule_id: "save-v1",
      action: Keyword.get(opts, :action, "members.add"),
      observation_id: Context.id("obs_" <> hex <> "_"),
      trigger_event_id: trigger,
      triggered_at: triggered,
      expires_at: usec(Keyword.get(opts, :expires_at, DateTime.add(triggered, 86_400))),
      reserved_at: Keyword.get(opts, :reserved_at, DateTime.add(sealed, -1)),
      pending_until: DateTime.add(sealed, 10),
      reserved_bytes: 49_152,
      projection: Keyword.get(opts, :projection, "prod-operation-v1")
    }
    |> Repo.insert!()
    |> finish(Keyword.get(opts, :state, :sealed), sealed, evidence)
  end

  defp finish(row, :pending, _, _), do: row

  defp finish(row, :sealed, sealed, evidence) do
    row
    |> Ecto.Changeset.change(
      state: :sealed,
      sealed_at: sealed,
      reserved_bytes: nil,
      pending_until: nil,
      evidence: evidence,
      encoded_bytes: byte_size(Jason.encode!(evidence))
    )
    |> Repo.update!()
  end

  defp evidence(trigger, stamp, gaps, duration) do
    %{
      "revision" => Context.id("rev_"),
      "duration_us" => duration,
      "threshold_us" => 750_000,
      "db" => %{
        "observed_queries" => 0,
        "timed_queries" => 0,
        "query_time_us" => 0,
        "repeated" => nil
      },
      "coverage" => %{
        "requested" => [stamp, stamp],
        "observed" => [stamp, stamp],
        "observation_end" => true,
        "gaps" => gaps,
        "sources" => %{"db" => "complete", "liveview" => "complete", "trace" => "disabled"},
        "complete" => gaps == [],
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
          "duration_us" => duration
        }
      ]
    }
  end
end
