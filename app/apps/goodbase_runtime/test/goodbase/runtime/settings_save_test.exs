defmodule GoodBase.Runtime.SettingsSaveTest do
  use GoodBaseWeb.ConnCase, async: false

  alias GoodBase.Runtime
  alias GoodBase.Runtime.Diagnostics.Reducer
  alias GoodBase.Runtime.Observation.{Cuts, Store, Views}
  alias GoodBase.Runtime.SettingsSave

  setup :register_and_log_in_user
  setup {SettingsSave, :start_recorder}

  test "only the armed connected view contributes the save, queries and audit marker", context do
    selected = SettingsSave.connect(context)
    other = SettingsSave.connect(context)
    handle = Views.handle()

    ctx = %{
      runtime_id: handle.runtime_id,
      epoch: handle.epoch,
      principal: "in_vm",
      deadline_us: 60_000_000
    }

    selector = Map.merge(selected.selector, %{"key" => "save-1", "grace_ms" => 50})
    assert {:ok, %{"data" => session}} = Runtime.request("observe.start", selector)
    id = session["observation_id"]
    ref = %{"observation_id" => id}

    assert {:ok, %{"data" => %{"observation_id" => ^id}}} =
             Runtime.request("observe.start", selector)

    SettingsSave.save(other)
    assert {:ok, %{"data" => %{"match" => "armed"}}} = Runtime.request("observe.get", ref)
    SettingsSave.save(selected)
    assert {:ok, _} = Runtime.request("observe.stop", ref)
    session = sealed(ref, 100)

    assert {:ok, %{"data" => %{"events" => events, "next_cursor" => nil}}} =
             Runtime.request("observe.events", Map.put(ref, "limit", 200))

    assert [%{"phase" => "start"} = first, %{"phase" => "stop"} = last] =
             Enum.filter(events, &(&1["kind"] == "lv.event"))

    assert first["view_id"] == session["selector"]["view_id"]
    assert first["event_id"] == session["root_event_id"]
    assert last["span_id"] == first["span_id"]
    assert is_integer(last["duration_us"])
    assert Enum.all?(events, &(&1["root_id"] == first["root_id"]))
    assert Enum.any?(events, &(&1["attrs"]["action"] == "account.settings_updated"))
    queries = Enum.filter(events, &(&1["kind"] == "db.query"))
    assert queries != []
    assert Enum.all?(queries, &(&1["parent_span_id"] == first["span_id"]))

    pinned = Map.put(ref, "revision", session["revision"])
    assert {:ok, %{"data" => %{"invocations" => [entry]}}} = Runtime.request("diagnose", pinned)
    assert entry["event_id"] == first["event_id"]

    assert {:ok, %{"data" => report}} =
             Runtime.request("diagnose", Map.put(pinned, "focus", entry["event_id"]))

    assert report["revision"] == session["revision"]
    assert report["focus"]["db"]["completions"] == length(queries)
    assert is_integer(report["metrics"]["db.repeat"]["value"])
    assert report["metrics"]["live_view.handler"]["value"] == last["duration_us"]

    for private <- [
          selected.selector["tab"],
          other.selector["tab"],
          selected.account.id,
          "America/Chicago",
          "Runtime private fixture"
        ] do
      refute Jason.encode!(events) =~ private
      refute Jason.encode!(report) =~ private
    end

    assert {:ok, revision} = Cuts.sealed_cut(ctx, id, session["revision"])
    bounds = revision.cut.bounds

    assert {:ok, batch} =
             Store.scan(%{
               epoch: ctx.epoch,
               after_seq: bounds.after_seq,
               through_seq: bounds.through_seq,
               limit: 2000
             })

    assert {:ok, facts} = Reducer.facts(revision, batch.rows, first["event_id"])
    assert facts["live_view.handler"]["value"] == last["duration_us"]
    assert facts["db.queries"]["value"] == length(queries)
  end

  defp sealed(ref, remaining) do
    assert {:ok, %{"data" => session}} = Runtime.request("observe.get", ref)

    if session["state"] == "sealed" do
      session
    else
      assert remaining > 0
      Process.sleep(10)
      sealed(ref, remaining - 1)
    end
  end
end
