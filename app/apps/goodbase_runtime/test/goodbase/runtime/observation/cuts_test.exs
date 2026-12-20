defmodule GoodBase.Runtime.Observation.CutsTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Observation.{Cuts, Event, Revision}

  @fixtures Path.expand("../../../fixtures/events", __DIR__)
  @query %{kind: nil, root_id: nil, limit: 2, traversal: :first}
  @window %{selector: :window, ttl_ms: 1000, grace_ms: 500, retry_digest: nil}
  @view "GoodBaseWeb.AccountSettingsLive"
  @labels %{
    {"lv.event", "view"} => MapSet.new([@view]),
    {"lv.event", "event", @view} => MapSet.new(["save"]),
    {"lv.render", "view"} => MapSet.new([@view]),
    {"db.query", "repo"} => MapSet.new(["GoodBase.Repo"]),
    {"domain.event", "name"} => MapSet.new(["audit.logged"]),
    {"domain.event", "action"} => MapSet.new(["account.settings_updated"]),
    {"job.enqueue", "job"} => MapSet.new(["DeliverJob"]),
    {"job.perform", "job"} => MapSet.new(["DeliverJob"])
  }

  defp fixture(name), do: Path.join(@fixtures, name <> ".json") |> File.read!() |> Jason.decode!()

  setup do
    save = fixture("save")
    table = :ets.new(:history, [:public])

    point = %{
      epoch: save["epoch"],
      mono_us: 1_000_000,
      latest_seq: 90,
      evicted_through: 90,
      oldest_us: nil,
      pending: 0,
      losses: %{}
    }

    :ets.insert(table, {:now, point})

    owner = self()

    store = %{
      checkpoint: fn -> current(table) end,
      scan: fn request -> scan(table, request) end,
      schedule: fn _, ttl, grace ->
        now = current(table)
        send(owner, {:registered, now.mono_us + ttl})
        send(owner, {:registered, now.mono_us + ttl + grace})
        {:ok, now, grace}
      end,
      close: fn grace ->
        now = current(table)
        send(owner, {:registered, now.mono_us + grace})

        case :ets.take(table, :close_error) do
          [] -> {:ok, now}
          [{_, reason}] -> {:error, reason}
        end
      end,
      cancel: fn _ -> :ok end,
      checkpoint_at: fn at -> %{:ets.lookup_element(table, {:deadline, at}, 2) | mono_us: at} end
    }

    opts = [
      store: store,
      name: nil,
      runtime_id: save["runtime_id"],
      enabled: [:lv, :db, :domain, :job, :render],
      now_us: fn -> current(table).mono_us end
    ]

    pid = start_supervised!({Cuts, opts})

    ctx = %{
      cuts: pid,
      epoch: point.epoch,
      runtime_id: save["runtime_id"],
      principal: "local",
      deadline_us: 999_000_000
    }

    trial = save["selected"]
    selector = %{view_id: trial["selector"]["view_id"], view: @view, event: "save"}

    claim =
      Map.merge(selector, %{
        epoch: point.epoch,
        claim: %{
          root_id: trial["root_id"],
          root_event_id: trial["root_event_id"],
          start_us: point.mono_us
        }
      })

    %{
      ctx: ctx,
      table: table,
      arms: Cuts.arms(pid),
      save: save,
      claim: claim,
      opts: %{@window | selector: selector}
    }
  end

  defp current(table), do: :ets.lookup_element(table, :now, 2)

  defp move(c, changes), do: :ets.insert(c.table, {:now, Map.merge(current(c.table), changes)})

  defp deadline(c, at, changes \\ %{}) do
    :ets.insert(c.table, {{:deadline, at}, Map.merge(current(c.table), changes)})
  end

  defp scan(table, request) do
    assert request.limit in 1..2000
    now = current(table)
    last = min(request.through_seq, request.after_seq + request.limit)

    rows =
      for seq <- (request.after_seq + 1)..last//1, seq > now.evicted_through do
        :ets.lookup_element(table, seq, 2)
      end

    if :ets.take(table, :evict_after_scan) != [] do
      :ets.insert(table, {:now, %{now | evicted_through: request.after_seq + 1}})
    end

    {:ok, %{rows: rows, examined_through: last, evicted_through: now.evicted_through}}
  end

  defp append(c, events) do
    seq = current(c.table).latest_seq

    for {event, n} <- Enum.with_index(events, seq + 1) do
      {:ok, staged} = Event.stage(c.ctx.epoch, Map.delete(event, "seq"), @labels)
      {:ok, row} = Event.commit(staged, c.ctx.epoch, n)
      :ets.insert(c.table, {n, row})
    end

    move(c, %{latest_seq: seq + length(events)})
  end

  defp open(c, opts) do
    assert {:ok, session} = Cuts.open(c.ctx, opts)
    session.cut.observation_id
  end

  defp sealed(c, id, retries \\ 50) when retries > 0 do
    case Cuts.sealed_cut(c.ctx, id, nil) do
      {:ok, pin} -> pin
      {:error, :observation_open} -> sealed(c, id, retries - 1)
    end
  end

  defp read(c, id, query \\ @query) do
    assert {:ok, page} = Cuts.events(c.ctx, id, query)
    page
  end

  defp seqs(page), do: Enum.map(page.events, & &1["seq"])

  test "first matching start consumes an exclusive arm even when staging fails", c do
    id = open(c, c.opts)
    assert {:error, :target_busy} = Cuts.open(c.ctx, c.opts)
    assert :unmatched = Cuts.claim(c.arms, %{c.claim | event: "validate"})
    assert :unmatched = Cuts.claim(c.arms, %{c.claim | view: "another"})
    assert :unmatched = Cuts.claim(c.arms, put_in(c.claim, [:claim, :start_us], 999_999))
    assert {:error, :recorder_restarted} = Cuts.claim(c.arms, %{c.claim | epoch: "old"})
    :sys.suspend(c.ctx.cuts)

    results =
      1..32 |> Task.async_stream(fn _ -> Cuts.claim(c.arms, c.claim) end) |> Enum.frequencies()

    :sys.resume(c.ctx.cuts)
    assert results == %{{:ok, {:ok, id}} => 1, {:ok, :unmatched} => 31}
    :ok = Cuts.target_lost(c.arms, c.ctx.epoch, c.claim.view_id)
    assert {:ok, stopped} = Cuts.stop(c.ctx, id)
    assert stopped.cut.match == c.claim.claim
    assert {:error, :target_busy} = Cuts.open(c.ctx, c.opts)
    deadline(c, 1_500_000)
    move(c, %{mono_us: 1_500_000})
    pin = sealed(c, id)
    assert [%{reason: :root_start_missing}] = pin.cut.coverage.gaps
    assert pin.cut.coverage.state == :partial
    refute open(c, c.opts) == id
  end

  test "stop and claim racing preserve exactly the atomic winner and never reopen", c do
    for _ <- 1..20 do
      id = open(c, %{c.opts | grace_ms: 0})
      task = Task.async(fn -> Cuts.claim(c.arms, c.claim) end)
      assert {:ok, stopped} = Cuts.stop(c.ctx, id)

      case Task.await(task) do
        :unmatched -> assert stopped.cut.match == :no_match
        {:ok, ^id} -> assert stopped.cut.match == c.claim.claim
      end

      assert :unmatched = Cuts.claim(c.arms, c.claim)
      assert sealed(c, id).cut.match == stopped.cut.match
    end
  end

  test "a busy close preserves the arm and an uncertain close stays fenced until resolved", c do
    id = open(c, %{c.opts | grace_ms: 0})
    :ets.insert(c.table, {:close_error, :busy})
    assert {:error, :busy} = Cuts.stop(c.ctx, id)
    assert {:ok, ^id} = Cuts.claim(c.arms, c.claim)
    assert {:ok, _} = Cuts.stop(c.ctx, id)
    assert sealed(c, id).cut.match == c.claim.claim

    second = open(c, %{c.opts | grace_ms: 0})
    :ets.insert(c.table, {:close_error, :timeout})
    assert {:error, :timeout} = Cuts.stop(c.ctx, second)
    assert :unmatched = Cuts.claim(c.arms, c.claim)
    assert sealed(c, second).cut.match == :no_match
  end

  test "lost target, scoped retry and metadata expiry", c do
    opts = %{c.opts | retry_digest: :crypto.hash(:sha256, "trial"), grace_ms: 0}
    id = open(c, opts)
    :ok = Cuts.target_lost(c.arms, c.ctx.epoch, c.claim.view_id)
    assert :unmatched = Cuts.claim(c.arms, c.claim)
    assert {:ok, _} = Cuts.stop(c.ctx, id)
    assert sealed(c, id).cut.match == :target_lost
    assert open(c, opts) == id
    assert {:error, :key_conflict} = Cuts.open(c.ctx, %{opts | ttl_ms: 3000})
    assert {:error, :observation_expired_or_unknown} = Cuts.get(%{c.ctx | principal: "other"}, id)
    assert {:error, :recorder_restarted} = Cuts.get(%{c.ctx | epoch: "other"}, id)
    assert {:error, :timeout} = Cuts.open(%{c.ctx | deadline_us: 1}, opts)
    move(c, %{mono_us: 301_000_000})
    assert {:error, :observation_expired_or_unknown} = Cuts.stop(c.ctx, id)
    refute open(c, opts) == id
  end

  test "idle expiry uses scheduled H and F, captures deltas once and fences claims", c do
    move(c, %{losses: %{{:db, :ingress_busy} => 4}})
    id = open(c, @window)
    target = open(c, c.opts)
    assert_receive {:registered, 2_000_000}
    assert_receive {:registered, 2_500_000}
    append(c, c.save["events"])
    deadline(c, 2_000_000, %{latest_seq: 99})
    deadline(c, 2_500_000, %{latest_seq: 100, pending: 2, losses: %{{:db, :ingress_busy} => 5}})
    move(c, %{mono_us: 3_000_000, losses: %{{:db, :ingress_busy} => 45}})
    assert :unmatched = Cuts.claim(c.arms, c.claim)
    assert {:ok, _} = Cuts.stop(c.ctx, id)
    pin = sealed(c, id)

    assert %{stop_seq: 99, through_seq: 100, close_us: 2_000_000, seal_us: 2_500_000} =
             pin.cut.bounds

    assert Enum.any?(pin.cut.coverage.gaps, &match?(%{reason: :pending_ingress, count: 2}, &1))

    assert Enum.any?(
             pin.cut.coverage.gaps,
             &match?(%{reason: :ingress_busy, scope: :node, count: 1}, &1)
           )

    assert sealed(c, target).cut.match == :no_match
    assert {:ok, %{cut: cut}} = Cuts.stop(c.ctx, id)
    assert cut == pin.cut
    assert List.last(read(c, id, %{@query | limit: 20}).events)["late"]
  end

  test "drain includes confirmed children only for the selected root, zero grace fixes F at H",
       c do
    job = fixture("late_job")
    id = open(c, c.opts)
    window = open(c, @window)
    zero = open(c, %{@window | grace_ms: 0})
    assert {:ok, ^id} = Cuts.claim(c.arms, c.claim)
    append(c, c.save["events"] ++ [hd(job["events"])])
    move(c, %{mono_us: 1_200_000})
    for obs <- [id, window, zero], do: assert({:ok, _} = Cuts.stop(c.ctx, obs))
    assert_receive {:registered, 1_700_000}
    append(c, tl(job["events"]))
    deadline(c, 1_700_000)
    move(c, %{mono_us: 1_800_000})
    assert sealed(c, id).cut.coverage.state == :covered
    assert sealed(c, window).cut.coverage.state == :unknown
    assert %{through_seq: 103, stop_seq: 103} = sealed(c, zero).cut.bounds
    query = %{@query | limit: 200}
    page = read(c, id, query)
    assert seqs(page) == List.flatten(fixture("cases")["selected_pages"]) ++ ~w(103 104 105)
    assert Enum.map(Enum.filter(page.events, & &1["late"]), & &1["seq"]) == job["late"]
    assert seqs(read(c, window, query)) == fixture("cases")["window"] ++ ["103"]
  end

  test "pending replay stays empty, first pages bind the root, exact filters and loss snapshot",
       c do
    id = open(c, c.opts)
    pending = read(c, id)
    assert pending.events == [] and pending.next_cursor == nil
    assert pending.cut.coverage.state == :pending
    assert {:ok, ^id} = Cuts.claim(c.arms, c.claim)
    append(c, c.save["events"])
    move(c, %{mono_us: 1_200_000, losses: %{{:lv, :handler_down} => 1}})
    page = read(c, id)
    assert [%{interval_us: {1_000_000, 1_200_000}}] = page.cut.coverage.gaps
    assert seqs(page) == ~w(91 94)
    assert byte_size(page.snapshot) <= 2048 and byte_size(page.next_cursor) <= 2048
    append(c, fixture("late_job")["events"])
    move(c, %{mono_us: 1_400_000, losses: %{{:lv, :handler_down} => 2}})
    assert read(c, id, %{@query | traversal: {:snapshot, pending.snapshot}}) == pending
    assert read(c, id, %{@query | traversal: {:snapshot, page.snapshot}}) == page
    next = %{@query | traversal: {:cursor, page.next_cursor}}
    assert seqs(read(c, id, next)) == ~w(95 96)
    assert seqs(read(c, id, %{@query | kind: "domain.event"})) == ["98"]
    assert read(c, id, %{@query | root_id: c.save["unrelated"]["root_id"]}).events == []

    for bad <- [
          %{next | limit: 5},
          %{next | kind: "lv.event"},
          %{next | traversal: {:snapshot, page.next_cursor}},
          %{next | traversal: {:cursor, page.next_cursor <> "A"}}
        ] do
      assert {:error, :invalid_cursor} = Cuts.events(c.ctx, id, bad)
    end
  end

  test "sealed revision survives unrelated commits and token expiry, intersecting eviction rotates it",
       c do
    id = open(c, %{c.opts | grace_ms: 0})
    assert {:ok, ^id} = Cuts.claim(c.arms, c.claim)
    append(c, c.save["events"])
    move(c, %{mono_us: 1_200_000})
    assert {:ok, _} = Cuts.stop(c.ctx, id)
    pin = sealed(c, id)
    assert pin.cut.coverage.state == :covered
    first = read(c, id)
    assert pin.id == first.revision
    append(c, fixture("late_job")["events"])
    move(c, %{mono_us: 61_200_000})

    assert {:error, :cursor_expired} =
             Cuts.events(c.ctx, id, %{@query | traversal: {:snapshot, first.snapshot}})

    assert {:ok, ^pin} = Cuts.sealed_cut(c.ctx, id, pin.id)
    page = read(c, id)
    move(c, %{evicted_through: 94})

    assert {:error, {:snapshot_evicted, {91, 94}}} =
             Cuts.events(c.ctx, id, %{@query | traversal: {:cursor, page.next_cursor}})

    assert {:error, :snapshot_changed} = Cuts.sealed_cut(c.ctx, id, pin.id)
    partial = sealed(c, id)
    assert partial.id != pin.id and partial.missing == {91, 94}
    assert :ok = Revision.check(partial, partial, 94)
    fresh = read(c, id)
    assert fresh.cut.coverage.state == :partial
    assert seqs(fresh) == ~w(95 96)
    assert fresh == read(c, id, %{@query | traversal: {:snapshot, fresh.snapshot}})
  end

  test "scan cap yields an empty continuation and byte cap leaves a whole record for the next page",
       c do
    id = open(c, @window)
    query = Enum.at(c.save["events"], 2)
    append(c, List.duplicate(query, 2000) ++ [hd(c.save["events"])])
    filter = %{@query | kind: "lv.event"}
    empty = read(c, id, filter)
    assert empty.examined == 2000 and empty.events == []
    assert seqs(read(c, id, %{filter | traversal: {:cursor, empty.next_cursor}})) == ["2091"]
    large = %{@query | limit: 200}
    first = read(c, id, large)
    assert first.examined in 1..199
    assert byte_size(Jason.encode!(first.events)) < 60_000
    second = read(c, id, %{large | traversal: {:cursor, first.next_cursor}})
    assert hd(seqs(second)) == Integer.to_string(91 + first.examined)
  end

  test "reconciliation pairs reversed arrivals, reports open spans and missing parents only at seal",
       c do
    id = open(c, %{@window | grace_ms: 0})
    [start, _, child | _] = c.save["events"]
    append(c, [child, start])
    move(c, %{mono_us: 1_200_000})
    assert read(c, id).cut.coverage.gaps == []
    assert {:ok, _} = Cuts.stop(c.ctx, id)

    assert Enum.sort(Enum.map(sealed(c, id).cut.coverage.gaps, & &1.reason)) == [
             :open_span,
             :parent_missing
           ]

    replacement =
      Enum.map(c.save["events"], fn e -> Map.update!(e, "mono_us", &(&1 + 200_000)) end)

    reversed = open(c, %{@window | grace_ms: 0})
    append(c, Enum.reverse(replacement))
    move(c, %{mono_us: 1_400_000})
    assert {:ok, _} = Cuts.stop(c.ctx, reversed)
    assert sealed(c, reversed).cut.coverage.gaps == []
  end

  test "reject invalid inputs and excess sessions without displacing existing arms", c do
    assert {:error, :unsupported_selector} = Cuts.open(c.ctx, %{c.opts | ttl_ms: 0})
    id = open(c, c.opts)
    for _ <- 1..15, do: open(c, @window)
    assert {:error, :capacity} = Cuts.open(c.ctx, @window)
    assert {:ok, ^id} = Cuts.claim(c.arms, c.claim)
    assert {:error, :invalid_cursor} = Cuts.events(c.ctx, id, %{@query | limit: 201})
    assert :ok = stop_supervised(Cuts)
    assert {:error, :recorder_restarted} = Cuts.claim(c.arms, c.claim)
  end

  test "an overtake invalidates the page and prevents a complete reconciliation", c do
    id = open(c, %{@window | grace_ms: 0})
    append(c, List.duplicate(hd(c.save["events"]), 513))
    move(c, %{mono_us: 1_200_000})
    :ets.insert(c.table, {:evict_after_scan, true})
    assert {:ok, %{cut: %{state: :draining}}} = Cuts.stop(c.ctx, id)
    pin = sealed(c, id)
    assert pin.missing == {91, 91}
    assert [%{reason: :reconciliation_incomplete}] = pin.cut.coverage.gaps

    other = open(c, @window)
    append(c, c.save["events"])
    :ets.insert(c.table, {:evict_after_scan, true})
    assert {:error, {:snapshot_evicted, {604, 604}}} = Cuts.events(c.ctx, other, @query)
  end

  test "tokens remain bounded and replayable across all counter slots", c do
    id = open(c, c.opts)
    assert {:ok, ^id} = Cuts.claim(c.arms, c.claim)
    append(c, c.save["events"])

    losses =
      for family <- [:all, :http, :lv, :domain, :job, :db, :async, :render, :equality],
          reason <- [
            :ingress_busy,
            :oversize,
            :projection,
            :context_lost,
            :mapping_lost,
            :handler_down,
            :pending_ingress,
            :root_start_missing,
            :open_span,
            :parent_missing,
            :reconciliation_incomplete,
            :enqueue_unknown,
            :source_disabled,
            :prehistory_unknown
          ],
          into: %{} do
        {{family, reason}, :rand.uniform(9_223_372_036_854_775_807)}
      end

    move(c, %{mono_us: 1_200_000, losses: losses})
    page = read(c, id)
    assert byte_size(page.snapshot) <= 2048
    assert byte_size(page.next_cursor) <= 2048
    assert read(c, id, %{@query | traversal: {:snapshot, page.snapshot}}) == page
  end

  test "idle sessions disappear even if housekeeping missed the whole retention interval", c do
    id = open(c, c.opts)
    move(c, %{mono_us: 302_500_000})
    assert {:error, :observation_expired_or_unknown} = Cuts.get(c.ctx, id)
    assert open(c, c.opts) != id
  end

  test "interleaved tabs keep independent roots and stable pages across a zero-grace TTL", c do
    trial = c.save["unrelated"]
    selector = %{c.opts.selector | view_id: trial["selector"]["view_id"]}

    claim = %{
      c.claim
      | view_id: selector.view_id,
        claim: %{
          root_event_id: trial["root_event_id"],
          root_id: trial["root_id"],
          start_us: 1_005_000
        }
    }

    first = open(c, %{c.opts | grace_ms: 0})
    second = open(c, %{c.opts | grace_ms: 0, selector: selector})
    move(c, %{mono_us: 1_005_000})
    assert {:ok, ^second} = Cuts.claim(c.arms, claim)
    assert {:ok, ^first} = Cuts.claim(c.arms, c.claim)
    append(c, c.save["events"])
    move(c, %{mono_us: 1_200_000})
    assert {:ok, _} = Cuts.stop(c.ctx, first)
    assert {:ok, %{cut: %{state: :open}}} = Cuts.get(c.ctx, second)
    deadline(c, 2_000_000)
    append(c, fixture("late_job")["events"])
    move(c, %{mono_us: 3_000_000})
    assert %{stop_seq: 102, through_seq: 102} = sealed(c, second).cut.bounds

    pages =
      Stream.unfold(:first, fn
        nil ->
          nil

        traversal ->
          page = read(c, first, %{@query | traversal: traversal})
          {seqs(page), if(page.next_cursor, do: {:cursor, page.next_cursor})}
      end)

    assert Enum.to_list(pages) == fixture("cases")["selected_pages"]
    assert seqs(read(c, second, %{@query | limit: 200})) == fixture("cases")["unrelated"]

    assert {:error, :invalid_cursor} =
             Cuts.events(c.ctx, first, %{
               @query
               | traversal: {:snapshot, read(c, second).snapshot}
             })
  end

  test "sealed metadata is capped without stealing older sessions", c do
    ids =
      for _ <- 1..64 do
        id = open(c, %{@window | grace_ms: 0})
        assert {:ok, _} = Cuts.stop(c.ctx, id)
        assert sealed(c, id).cut.state == :sealed
        id
      end

    assert {:error, :capacity} = Cuts.open(c.ctx, @window)
    assert {:ok, _} = Cuts.get(c.ctx, hd(ids))
  end
end
