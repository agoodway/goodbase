defmodule GoodBase.Runtime.Verification.SampleTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Contract.{Envelope, Features, Request}
  alias GoodBase.Runtime.Observation.{Cut, Event, Revision}
  alias GoodBase.Runtime.Observation.Cuts.Coverage
  alias GoodBase.Runtime.Verification.Artifacts.Helper
  alias GoodBase.Runtime.Verification.Sample

  @op "verify.sample"
  @fixtures Path.expand("../../../fixtures", __DIR__)

  defmodule Reader do
    def read(ctx, id, nil, limit) do
      send(self(), {:read, id, limit})
      ctx.read
    end

    def check(ctx, revision) do
      send(self(), {:check, revision})
      ctx.check
    end
  end

  setup do
    save = fixture("events/save")
    selected = save["selected"]
    selector = selected["selector"]
    coverage = Coverage.new([:lv, :db, :domain, :render, :job, :equality])

    cut = %Cut{
      state: :sealed,
      runtime_id: save["runtime_id"],
      epoch: save["epoch"],
      observation_id: selected["observation_id"],
      selector: %{view_id: selector["view_id"], event: selector["event"], view: selector["view"]},
      match: %{
        root_id: selected["root_id"],
        root_event_id: selected["root_event_id"],
        start_us: 1_000_000
      },
      bounds: %{
        after_seq: 90,
        stop_seq: 102,
        through_seq: 102,
        open_us: 1_000_000,
        close_us: 1_200_000,
        seal_us: 1_700_000
      },
      coverage: %{coverage | state: :covered}
    }

    {:ok, revision} = Revision.bind(cut, 0, selected["revision"])
    rows = rows(save)

    read = %{
      revision: revision,
      rows: Enum.filter(rows, &match?({:ok, _}, Cut.project(cut, &1))),
      examined: 12,
      scan_limit: false
    }

    identity = %{
      worktree_id: save["worktree_id"],
      runtime_id: cut.runtime_id,
      environment: "test",
      build_id: "build_a"
    }

    params = %{
      "observation_id" => cut.observation_id,
      "epoch" => cut.epoch,
      "root" => Map.take(selector, ~w(view event)),
      "scan_limit" => 10_000
    }

    ctx = %{
      identity: identity,
      profile: :dev_local,
      principal: :in_vm,
      grants: MapSet.new(~w(observation.v1 verification.v1 diagnostics.v1)),
      deadline_ms: System.monotonic_time(:millisecond) + 5000,
      reader: Reader,
      db_profile: "sandbox.warm.v1",
      anchor_utc: ~U[2026-12-13 15:00:00.000000Z],
      cut_ctx: %{
        runtime_id: cut.runtime_id,
        epoch: cut.epoch,
        worktree_id: identity.worktree_id,
        check: :ok
      },
      observation_context: fn ctx -> {:ok, Map.put(ctx.cut_ctx, :read, {:ok, ctx.read})} end,
      read: read
    }

    %{ctx: ctx, params: params, rows: rows}
  end

  defp fixture(name), do: Path.join(@fixtures, name <> ".json") |> File.read!() |> Jason.decode!()

  defp rows(save) do
    keys = fixture("events/private")["equality_hex_by_event"]

    for event <- save["events"] do
      key = keys[event["event_id"]]

      %Event{
        epoch: save["epoch"],
        payload: event,
        visibility: :public,
        bytes: byte_size(Jason.encode!(event)),
        equality: if(key, do: Base.decode16!(key, case: :lower))
      }
    end
  end

  defp sample(ctx, params) do
    assert {:ok, data, gaps} = Sample.handle(ctx, @op, params)
    assert_receive {:check, revision}
    assert revision == ctx.read.revision
    assert Sample.valid?(@op, data)
    {data, gaps}
  end

  defp reply(request) do
    assert %{"ok" => true, "data" => data} =
             request |> Jason.encode!() |> Helper.reply() |> Jason.decode!()

    data
  end

  defp freeze(data) do
    reply(%{
      mode: "freeze",
      manifest: Jason.encode!(fixture("facts/save.manifest")),
      trials: [Jason.encode!(data)]
    })
  end

  defp verdict(data) do
    policy = fixture("facts/save.policy") |> Map.update!("checks", &Enum.take(&1, 1))
    reply(%{mode: "assert", run: Jason.encode!(freeze(data)), policy: Jason.encode!(policy)})
  end

  test "closed request and success shapes survive P1 revalidation and actual helper freeze", %{
    ctx: ctx,
    params: p
  } do
    assert {:ok, features} = Features.bind([{"verification.v1", Sample}])

    meta =
      Map.merge(ctx.identity, %{
        features: features,
        captured_at: "2026-12-13T15:01:00.000Z",
        duration_ms: 1
      })

    assert {:ok, request} = Request.local(@op, p, [], meta)
    {data, []} = sample(ctx, request["params"])
    assert_receive {:read, _, 10_000}
    refute_received {:read, _, _}
    assert {:ok, %{"data" => ^data}} = Envelope.success(request, meta, data)
    expected = fixture("facts/save.facts") |> Map.put("process_id", nil)
    assert Map.drop(data, ~w(environment build_id examined)) == expected
    assert data["examined"] == 12
    assert freeze(data)["samples"] == fixture("facts/save.run")["samples"]
    refute Jason.encode!(data) =~ "abababab"

    for bad <- [
          Map.put(data, "sql", "secret"),
          Map.delete(data, "examined"),
          put_in(data["environment"]["capture"]["params"], "secret"),
          put_in(data["metrics"]["db.total"]["value"], -1),
          put_in(data["metrics"]["db.total"]["refs"], [%{"id" => "raw"}]),
          put_in(data["repos"], ["secret/password"]),
          put_in(data["started_at"], "yesterday")
        ],
        do: refute(Sample.valid?(@op, bad))
  end

  test "rejects injected fields, invalid labels, mismatched epoch and out-of-range budgets", %{
    params: p
  } do
    for bad <- [
          Map.put(p, "file", "secret"),
          Map.delete(p, "root"),
          put_in(p["root"]["view"], "bad/name"),
          put_in(p["root"]["pid"], "secret"),
          %{p | "epoch" => "ep_" <> String.duplicate("0", 32)},
          %{p | "scan_limit" => 0},
          %{p | "scan_limit" => 10_001},
          %{p | "scan_limit" => 1.0}
        ] do
      assert {:error, :invalid_request} = Sample.normalize(@op, bad)
    end
  end

  test "denies before touching observation state", %{ctx: ctx, params: p} do
    ctx = %{ctx | observation_context: fn _ -> flunk("unexpected lookup") end}

    for grant <- ~w(observation.v1 verification.v1) do
      assert {:error, :access_denied} =
               Sample.handle(%{ctx | grants: MapSet.delete(ctx.grants, grant)}, @op, p)
    end

    assert {:error, :access_denied} = Sample.handle(%{ctx | profile: :production}, @op, p)

    assert {:error, :timeout} =
             Sample.handle(%{ctx | deadline_ms: System.monotonic_time(:millisecond)}, @op, p)
  end

  test "pins identity, epoch, observation and revision through release", %{ctx: ctx, params: p} do
    assert {:error, :identity_mismatch} =
             Sample.handle(put_in(ctx.cut_ctx.worktree_id, "another"), @op, p)

    assert {:error, :recorder_restarted} =
             Sample.handle(put_in(ctx.cut_ctx.epoch, "another"), @op, p)

    refute_received {:read, _, _}

    assert {:error, :identity_mismatch} =
             Sample.handle(put_in(ctx.read.revision.cut.runtime_id, "another"), @op, p)

    assert {:error, :snapshot_changed} =
             Sample.handle(put_in(ctx.read.revision.cut.observation_id, "another"), @op, p)

    assert {:error, :observation_open} =
             Sample.handle(put_in(ctx.read.revision.cut.state, :draining), @op, p)

    for code <- [
          :snapshot_changed,
          :recorder_restarted,
          :observation_expired_or_unknown,
          :timeout
        ] do
      assert {:error, ^code} = Sample.handle(put_in(ctx.cut_ctx.check, {:error, code}), @op, p)
    end
  end

  test "observation-only checks pass independently and exceptional termination fails the gate", %{
    ctx: ctx,
    params: p
  } do
    ctx = %{ctx | grants: MapSet.delete(ctx.grants, "diagnostics.v1"), principal: :same_uid}
    {data, [%{"code" => "unavailable"}]} = sample(ctx, p)
    assert verdict(data)["status"] == "pass"

    for metric <- ~w(live_view.handler db.queries db.total db.repeat) do
      assert %{"value" => nil, "gaps" => [%{"code" => "unsupported_metric"}]} =
               data["metrics"][metric]
    end

    rows = List.update_at(ctx.read.rows, -1, &put_in(&1.payload["phase"], "exception"))
    {failed, _} = sample(put_in(ctx.read.rows, rows), p)
    assert failed["metrics"]["observation.exceptions"]["value"] == 1
    assert verdict(failed)["gate"]["candidate"] == "fail"
    {open, _} = sample(put_in(ctx.read.rows, Enum.drop(rows, -1)), p)
    assert verdict(open)["status"] == "inconclusive"
  end

  test "limits charge examined rows and cannot certify absence", %{ctx: ctx, params: p} do
    p = %{p | "scan_limit" => 1}
    assert {:error, :invalid_projection} = Sample.handle(ctx, @op, p)
    read = %{ctx.read | rows: [], examined: 1, scan_limit: true}
    {data, [%{"code" => "scan_limit"}]} = sample(%{ctx | read: read}, p)
    assert_receive {:read, _, 1}
    assert data["examined"] == 1
    assert verdict(data)["status"] == "inconclusive"
  end

  test "contamination blocks timing alone, equality denial only blocks repeats", %{
    ctx: ctx,
    params: p
  } do
    for trace <- [:active, :unknown] do
      {data, _} = sample(put_in(ctx.read.revision.cut.coverage.trace, trace), p)
      assert data["metrics"]["db.queries"]["value"] == 4
      assert data["metrics"]["db.total"]["value"] == nil
      assert data["metrics"]["live_view.handler"]["value"] == nil
      assert verdict(data)["status"] == "pass"
    end

    {data, _} = sample(Map.put(ctx, :equality, false), p)
    assert data["metrics"]["db.repeat"]["value"] == nil
    assert data["metrics"]["db.total"]["value"] == 70_000
  end

  test "deduplicates exact repeats and rejects conflicting or mixed-epoch evidence", %{
    ctx: ctx,
    params: p
  } do
    first = hd(ctx.read.rows)
    {data, []} = sample(put_in(ctx.read.rows, [first | ctx.read.rows]), p)
    assert data["metrics"]["observation.roots"]["value"] == 1
    conflict = put_in(first.payload["attrs"]["event"], "validate")

    assert {:error, :snapshot_changed} =
             Sample.handle(put_in(ctx.read.rows, [conflict | ctx.read.rows]), @op, p)

    assert {:error, :recorder_restarted} =
             Sample.handle(put_in(ctx.read.rows, [%{first | epoch: "other"}]), @op, p)
  end

  test "window roots require one exact, visible match", %{ctx: ctx, rows: rows, params: p} do
    cut = %{ctx.read.revision.cut | match: :window, selector: :window}
    ctx = put_in(ctx.read.revision.cut, cut)
    {multiple, _} = sample(put_in(ctx.read.rows, rows), p)
    assert multiple["metrics"]["observation.roots"]["value"] == 2
    assert verdict(multiple)["status"] == "fail"
    {zero, _} = sample(put_in(ctx.read.rows, []), p)
    assert zero["metrics"]["observation.roots"]["value"] == 0
    assert verdict(zero)["status"] == "fail"
    hidden = List.update_at(rows, 0, &put_in(&1.payload["attrs"]["event"], "other"))
    {unknown, _} = sample(put_in(ctx.read.rows, hidden), p)
    assert verdict(unknown)["status"] == "inconclusive"
  end

  test "loss affects only dependent checks, with a known exceptional root preserved", %{
    ctx: ctx,
    params: p
  } do
    gap = Coverage.gap(:db, :ingress_busy, :node, :possible, 2)
    cut = Coverage.update(ctx.read.revision.cut, [gap], nil)
    {data, _} = sample(put_in(ctx.read.revision.cut, cut), p)
    assert verdict(data)["status"] == "pass"
    assert data["metrics"]["db.queries"]["gaps"] == [%{"code" => "dropped", "lost" => 2}]
    assert data["metrics"]["live_view.handler"]["value"] == 180_000

    cut = Coverage.update(cut, [%{gap | family: :all}], nil)
    ctx = put_in(ctx.read.revision.cut, cut)
    {unknown, _} = sample(ctx, p)
    assert verdict(unknown)["status"] == "inconclusive"
    rows = List.update_at(ctx.read.rows, -1, &put_in(&1.payload["phase"], "exception"))
    {failed, _} = sample(put_in(ctx.read.rows, rows), p)
    assert verdict(failed)["status"] == "fail"
  end

  test "an evicted prefix cannot prove zero or certify completeness", %{ctx: ctx, params: p} do
    read = %{
      ctx.read
      | revision: %{ctx.read.revision | missing: {91, 91}},
        rows: tl(ctx.read.rows)
    }

    {data, _} = sample(%{ctx | read: read}, p)
    assert data["root_id"] == nil

    assert Enum.all?(data["metrics"], fn {_, fact} ->
             fact["value"] == nil and fact["gaps"] == [%{"code" => "evicted", "lost" => nil}]
           end)

    assert verdict(data)["status"] == "inconclusive"
  end

  test "unknown build and environment are explicit helper warnings", %{ctx: ctx, params: p} do
    ctx = put_in(ctx.identity.build_id, nil)
    {data, gaps} = sample(%{ctx | db_profile: nil}, p)
    assert Enum.any?(gaps, &(&1["section"] == "build_id"))
    [trial] = freeze(data)["samples"]
    assert Enum.map(trial["gaps"], & &1["code"]) == ["not_comparable", "build_unavailable"]
    {local, _} = sample(Map.delete(ctx, :db_profile), p)
    assert local["environment"]["db_profile"] =~ "postgres.sandbox."
  end

  test "late attributed exceptions count once without failing the root gate", %{
    ctx: ctx,
    params: p
  } do
    late = fixture("events/late_job") |> Map.put("epoch", p["epoch"]) |> rows()
    [enqueue, start, stop] = late
    exception = put_in(stop.payload["phase"], "exception")
    cut = ctx.read.revision.cut
    bounds = %{cut.bounds | stop_seq: 103, through_seq: 105}
    ctx = put_in(ctx.read.revision.cut.bounds, bounds)

    read = %{
      ctx.read
      | rows: ctx.read.rows ++ [enqueue, start, exception, exception],
        examined: 16
    }

    ctx = %{ctx | read: read, grants: MapSet.delete(ctx.grants, "diagnostics.v1")}
    {data, _} = sample(ctx, p)
    assert data["metrics"]["observation.exceptions"]["value"] == 1
    assert %{"gate" => %{"candidate" => "pass"}, "status" => "fail"} = verdict(data)
  end
end
