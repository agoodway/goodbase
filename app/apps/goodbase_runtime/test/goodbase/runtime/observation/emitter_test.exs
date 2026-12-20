defmodule GoodBase.Runtime.Observation.EmitterTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GoodBase.Runtime.Observation.{Emitter, Event, Schema}
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias Phoenix.LiveView.{Lifecycle, Socket, Utils}

  @query [:goodbase, :repo, :query]
  @audit [:goodbase, :audit, :logged]
  @mount [:phoenix, :live_view, :mount]
  @event [:phoenix, :live_view, :handle_event]
  @component [:phoenix, :live_component, :handle_event]
  @router [:phoenix, :router_dispatch]
  @view "GoodBaseWeb.AccountSettingsLive"
  @secret "private-canary"
  @digest :crypto.hash(:sha256, "tab")
  @anchor ~U[2026-12-13 15:00:00.000000Z]
  @epoch "ep_" <> String.duplicate("1", 32)

  setup do
    {:ok, _} = Application.ensure_all_started(:telemetry)
    :ets.new(__MODULE__, [:named_table, :ordered_set, :public])

    opts = [
      store: __MODULE__,
      repo: &repo/2,
      claim: &claim/1,
      mount_start: &mount_start/1,
      mount_stop: &mount_stop/4,
      domains: %{[:example, :changed] => "example.changed"},
      labels: %{
        {"http.request", "route"} => MapSet.new(["/settings/:id"]),
        {"lv.component_event", "component"} => MapSet.new(["Example.Form"]),
        {"lv.component_event", "event", "Example.Form"} => MapSet.new(["submit"])
      }
    ]

    start_supervised!({Emitter, opts})
    %{opts: opts}
  end

  def ingress do
    {:ok, %{epoch: @epoch, origin_native: System.monotonic_time(), anchor_utc: @anchor}}
  end

  defp record(item) do
    :ets.insert(__MODULE__, {System.unique_integer([:positive, :monotonic]), item})
    :ok
  end

  def stage(_, row) do
    case Process.delete(:stage_failure) do
      :busy -> {:error, :ingress_busy}
      {:missing, table} -> :ets.insert(table, {1, row})
      nil -> record(row)
    end
  end

  def record_loss(_, family, reason), do: record({:loss, family, reason})

  defp repo(_, %{failure: :raise}), do: raise(@secret)
  defp repo(_, %{failure: :throw}), do: throw(@secret)
  defp repo(_, %{failure: :exit}), do: exit(@secret)

  defp repo(_, %{failure: :bad}),
    do: {:ok, %{"result" => "ok", "query" => @secret}, nil, [], :disabled}

  defp repo(_, %{failure: :error}), do: {:error, :projection}
  defp repo(_, %{ignore: true}), do: :ignore

  defp repo(%{duration_us: duration}, %{query: @secret}) do
    {:ok, %{"operation" => "SELECT", "result" => "ok"}, duration, ["timing_missing"],
     {:epoch_hmac, @digest}}
  end

  defp mount_start(%{assigns: %{tag: @secret}}) do
    record(:digest)
    @digest
  end

  defp mount_start(_), do: nil

  defp mount_stop(@digest, id, view, pid), do: record({:bound, id, view, pid})

  defp claim(request) do
    record({:claim, request})
    :unmatched
  end

  defp records, do: for({_, entry} <- :ets.tab2list(__MODULE__), do: entry)
  defp events, do: for(%Event{payload: event} <- records(), do: event)

  defp socket,
    do: %Socket{
      view: GoodBaseWeb.AccountSettingsLive,
      transport_pid: self(),
      root_pid: self(),
      assigns: %{tag: @secret}
    }

  defp metadata,
    do: %{
      socket: socket(),
      uri: nil,
      session: %{},
      event: "save",
      params: %{"password" => @secret}
    }

  defp query, do: :telemetry.execute(@query, %{duration_us: 340}, %{query: @secret})

  defp span(name, meta, fun \\ fn -> :ok end),
    do: :telemetry.span(name, meta, fn -> {fun.(), meta} end)

  test "the root is claimed before staging, mount publishes only on stop and repeated saves share only the view" do
    span(@mount, metadata(), fn -> assert [:digest, %Event{}] = records() end)

    span(@event, metadata(), fn ->
      query()
      :telemetry.execute(@audit, %{}, %{action: "account.settings_updated", account_id: @secret})
    end)

    span(@event, metadata())

    assert [
             :digest,
             %Event{},
             {:bound, id, @view, pid},
             %Event{},
             {:claim, request},
             %Event{},
             %Event{equality: @digest},
             %Event{},
             %Event{},
             {:claim, second},
             %Event{},
             %Event{}
           ] = records()

    assert pid == self()
    assert Schema.id?(id, "lv_")
    [mount, stop, first, db, audit, done, again, _] = events()
    assert mount["span_id"] == stop["span_id"]
    assert first["view_id"] == id and again["view_id"] == id

    assert request == %{
             epoch: @epoch,
             view_id: id,
             view: @view,
             event: "save",
             claim: %{
               root_id: first["root_id"],
               root_event_id: first["event_id"],
               start_us: first["mono_us"]
             }
           }

    assert second.claim.root_id != request.claim.root_id
    assert done["span_id"] == first["span_id"]
    assert db["duration_us"] == 340 and db["flags"] == ["timing_missing"]
    assert audit["attrs"] == %{"name" => "audit.logged", "action" => "account.settings_updated"}
    assert Enum.all?([db, audit], &(&1["parent_span_id"] == first["span_id"]))
    assert Enum.map(events(), & &1["emitter_seq"]) == Enum.map(1..8, &to_string/1)
    assert {:ok, at, 0} = DateTime.from_iso8601(db["at"])
    assert DateTime.diff(at, @anchor, :microsecond) == db["mono_us"]
    refute :erlang.term_to_binary(records()) =~ @secret
  end

  test "two overlapping real spans isolate claims, emitter order and synchronous queries" do
    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          span(@mount, metadata())

          span(@event, metadata(), fn ->
            send(parent, {:ready, self()})
            assert_receive :release, 2000
            query()
          end)
        end)
      end

    assert_receive {:ready, one}, 2000
    assert_receive {:ready, two}, 2000
    send(two, :release)
    send(one, :release)
    Enum.each(tasks, &Task.await/1)
    groups = Enum.group_by(events(), & &1["emitter_id"])
    assert map_size(groups) == 2
    assert length(Enum.uniq(for {:claim, c} <- records(), do: c.view_id)) == 2

    for {_, rows} <- groups do
      assert [_, _, start, db, stop] = rows
      assert db["parent_span_id"] == start["span_id"]
      assert db["root_id"] == stop["root_id"]
      assert db["emitter_seq"] == "4"
    end

    assert length(Enum.uniq(for %{"kind" => "db.query"} = db <- events(), do: db["root_id"])) == 2
  end

  def mount(_params, _session, socket) do
    query()
    {:ok, socket}
  end

  def handle_params(_params, _uri, socket) do
    query()
    {:noreply, socket}
  end

  defp live_mount(socket) do
    socket = %{socket | private: %{lifecycle: %Lifecycle{}}}
    Utils.maybe_call_live_view_mount!(socket, __MODULE__, %{}, %{"secret" => @secret})
  end

  test "LiveView's mount and params callbacks reuse the incarnation across distinct roots" do
    socket = live_mount(socket())
    assert {:noreply, ^socket} = Utils.call_handle_params!(socket, __MODULE__, true, %{}, @secret)
    [mount, first, _, params, second, _] = events()
    assert mount["view_id"] == params["view_id"]
    assert mount["root_id"] != params["root_id"]
    assert first["parent_span_id"] == mount["span_id"]
    assert second["parent_span_id"] == params["span_id"]
    refute :erlang.term_to_binary(records()) =~ @secret
  end

  def init(fun), do: fun
  def call(conn, fun), do: fun.(conn)

  test "Phoenix router nesting and disconnected LiveView work use direct parents" do
    conn = Plug.Test.conn(:get, "/settings/" <> @secret)
    meta = %{log: false, conn: conn, route: "/settings/:id", path_params: %{"id" => @secret}}

    plug = fn conn ->
      :telemetry.execute(@router ++ [:start], %{}, meta)
      live_mount(%{socket() | transport_pid: nil})
      :telemetry.execute(@router ++ [:stop], %{duration: 2_000_000}, meta)
      Plug.Conn.put_status(conn, 201)
    end

    assert %{status: 201} =
             Phoenix.Router.__call__(
               conn,
               meta,
               {%{}, %{}},
               &Function.identity/1,
               {__MODULE__, plug}
             )

    query()
    [outer, inner, mount, db, _, finish, stop, afterward] = events()
    assert inner["parent_span_id"] == outer["span_id"]
    assert mount["parent_span_id"] == inner["span_id"]
    assert db["parent_span_id"] == mount["span_id"]
    assert db["root_id"] == outer["root_id"]
    assert mount["attrs"]["connected"] == false
    refute Map.has_key?(mount, "view_id")
    assert finish["duration_us"] == System.convert_time_unit(2_000_000, :native, :microsecond)
    assert stop["attrs"] == %{"method" => "GET", "route" => "/settings/:id", "status" => 201}
    assert afterward["evidence"] == "unlinked"
    refute :digest in records()
    refute :erlang.term_to_binary(records()) =~ @secret
  end

  test "component callbacks pair by context, nested work unwinds after exception and no component claims" do
    span(@mount, metadata())
    component = Map.merge(metadata(), %{component: Example.Form, event: "submit"})

    span(@event, metadata(), fn ->
      assert_raise RuntimeError, @secret, fn ->
        span(@component, component, fn ->
          query()
          raise @secret
        end)
      end

      query()
    end)

    span(@component, component)
    [_, _, save, nested, db, failed, afterward, _, standalone, _] = events()
    assert nested["attrs"]["component"] == "Example.Form"
    assert nested["attrs"]["event"] == "submit"
    assert nested["parent_span_id"] == save["span_id"]
    assert nested["span_id"] == db["parent_span_id"]
    assert nested["span_id"] == failed["span_id"] and failed["phase"] == "exception"
    assert afterward["parent_span_id"] == save["span_id"]
    assert standalone["evidence"] == "root" and standalone["view_id"] == save["view_id"]
    assert [_] = for({:claim, c} <- records(), do: c)
    refute :erlang.term_to_binary(records()) =~ @secret
  end

  test "only a successful connected root mount binds and only known events claim" do
    span(@mount, %{metadata() | socket: %{socket() | parent_pid: self()}})
    assert_raise RuntimeError, fn -> span(@mount, metadata(), fn -> raise @secret end) end
    span(@event, %{metadata() | event: @secret})
    span(@event, %{metadata() | event: String.duplicate(@secret, 10)})
    span([:phoenix, :live_view, :handle_params], metadata())
    assert [:digest] == Enum.reject(records(), &is_struct(&1, Event))
    [_, _, _, failed, other, _, long, _, params, _] = events()
    assert failed["phase"] == "exception"
    assert other["attrs"]["event"] == "other"
    refute Map.has_key?(long["attrs"], "event")
    assert "label_oversize" in long["flags"]
    assert params["kind"] == "lv.params"
    refute :erlang.term_to_binary(records()) =~ @secret
  end

  test "only explicit handoffs link tasks and nested exceptions restore the prior frame" do
    span(@event, metadata(), fn ->
      token = Emitter.capture_context()

      task =
        Task.async(fn ->
          query()

          assert :result ==
                   Emitter.with_context(token, fn ->
                     query()
                     :result
                   end)

          query()
        end)

      Task.await(task)
      assert catch_throw(Emitter.with_context(token, fn -> throw(@secret) end)) == @secret
      assert token == Emitter.capture_context()
      query()
    end)

    [save, unlinked, async, db, done, outside, local, failed, last, _] = events()
    assert unlinked["evidence"] == "unlinked" and outside["evidence"] == "unlinked"
    assert async["evidence"] == "propagated" and async["parent_span_id"] == save["span_id"]
    assert async["root_id"] == save["root_id"]
    assert db["parent_span_id"] == async["span_id"]
    assert done["phase"] == "stop" and done["span_id"] == async["span_id"]
    assert failed["phase"] == "exception" and failed["span_id"] == local["span_id"]
    assert last["parent_span_id"] == save["span_id"]
    assert Emitter.capture_context() == nil
  end

  test "a detached handler invalidates context and repair and restart never double subscribe", %{
    opts: opts
  } do
    :telemetry.execute(
      @event ++ [:start],
      %{system_time: System.system_time()},
      Map.put(metadata(), :telemetry_span_context, make_ref())
    )

    token = Emitter.capture_context()
    assert token
    assert :ok = :telemetry.detach({Emitter, :db})
    assert %{intervals: %{db: {from, to}}} = Emitter.health()
    assert from <= to
    assert {:loss, :db, :handler_down} in records()
    assert Emitter.capture_context() == nil
    Emitter.with_context(token, &query/0)
    assert [_, %{"evidence" => "unlinked"}] = events()
    assert :ok = stop_supervised(Emitter)
    query()
    assert length(events()) == 2
    start_supervised!({Emitter, opts})
    query()
    assert length(events()) == 3
    assert [_] = Enum.filter(:telemetry.list_handlers(@query), &(&1.id == {Emitter, :db}))
  end

  test "repair preserves view identity unless mount evidence itself was interrupted" do
    span(@mount, metadata())
    :ok = :telemetry.detach({Emitter, :db})
    Emitter.health()
    span(@event, metadata())
    :ok = :telemetry.detach({Emitter, :lv})
    Emitter.health()
    span(@event, metadata())
    assert [mount, _, first, _, later, _] = events()
    assert mount["view_id"] == first["view_id"]
    refute Map.has_key?(later, "view_id")
    assert [claim] = for({:claim, request} <- records(), do: request)
    assert claim.view_id == mount["view_id"]
  end

  test "projection failures, thrown callbacks and missing tables leave the caller and frame intact" do
    log =
      capture_log(fn ->
        assert :result ==
                 span(@event, metadata(), fn ->
                   for failure <- [:raise, :throw, :exit, :bad, :error] do
                     :telemetry.execute(@query, %{}, %{failure: failure})
                   end

                   :telemetry.execute(@query, %{}, %{ignore: true})
                   table = :ets.new(:ingress, [:set])
                   :ets.delete(table)
                   Process.put(:stage_failure, {:missing, table})
                   query()
                   query()
                   :result
                 end)
      end)

    refute log =~ @secret
    assert Enum.count(records(), &(&1 == {:loss, :db, :projection})) == 6
    assert [start, db, stop] = events()
    assert db["parent_span_id"] == start["span_id"]
    assert stop["span_id"] == start["span_id"]
    refute :erlang.term_to_binary(records()) =~ @secret
    assert Emitter.health().intervals == %{}
  end

  test "lost start keeps claim and parent while mismatches discard stale state" do
    span(@mount, metadata())
    Process.put(:stage_failure, :busy)
    span(@event, metadata(), &query/0)
    [_, _, db, stop] = events()
    assert [claim] = for({:claim, c} <- records(), do: c.claim)
    assert claim.root_id == db["root_id"]
    assert db["parent_span_id"] == stop["span_id"]

    for phase <- [:start, :stop] do
      :telemetry.execute(
        @event ++ [phase],
        %{system_time: System.system_time(), duration: 1},
        Map.put(metadata(), :telemetry_span_context, make_ref())
      )
    end

    query()

    assert [_, %{"phase" => "stop", "evidence" => "unlinked"}, %{"evidence" => "unlinked"}] =
             Enum.drop(events(), 4)

    assert {:loss, :lv, :context_lost} in records()
  end

  test "depth overflow and a new endpoint fence abandoned dispatches" do
    meta = %{log: false, conn: %{method: "GET"}, route: @secret}
    for _ <- 1..17, do: :telemetry.execute(@router ++ [:start], %{}, meta)
    query()
    assert List.last(events())["evidence"] == "unlinked"
    :telemetry.execute(@router ++ [:start], %{}, meta)

    :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{
      conn: meta.conn,
      options: [log: false]
    })

    query()
    assert List.last(events())["evidence"] == "unlinked"
    assert {:loss, :http, :context_lost} in records()
    refute :erlang.term_to_binary(records()) =~ @secret
  end

  test "binding and claim callback failures cannot prevent staging or escape to telemetry", %{
    opts: opts
  } do
    stop_supervised!(Emitter)
    callbacks = [mount_stop: fn _, _, _, _ -> exit(@secret) end, claim: fn _ -> raise @secret end]
    start_supervised!({Emitter, Keyword.merge(opts, callbacks)})

    log =
      capture_log(fn ->
        span(@mount, metadata())
        assert :ok == span(@event, metadata(), &query/0)
      end)

    refute log =~ @secret
    assert Enum.count(records(), &(&1 == {:loss, :lv, :mapping_lost})) == 2
    assert [_, _, start, query, stop] = events()
    assert start["span_id"] == query["parent_span_id"]
    assert start["span_id"] == stop["span_id"]
  end

  test "a missing router terminal stays open and a later exception is never a successful stop" do
    meta = %{log: false, conn: %{method: "GET"}, route: "/settings/:id"}
    :telemetry.execute(@router ++ [:start], %{}, meta)

    :telemetry.execute([:phoenix, :endpoint, :start], %{}, %{
      conn: meta.conn,
      options: [log: false]
    })

    :telemetry.execute(@router ++ [:start], %{}, meta)
    :telemetry.execute(@router ++ [:exception], %{}, Map.put(meta, :reason, @secret))
    query()
    assert [open, next, failed, unlinked] = events()
    assert open["root_id"] != next["root_id"]
    assert failed["phase"] == "exception" and failed["span_id"] == next["span_id"]
    refute Map.has_key?(failed, "duration_us")
    assert unlinked["evidence"] == "unlinked"
    refute :erlang.term_to_binary(records()) =~ @secret
  end

  test "the frame and its handoff expire at the same microsecond" do
    {:ok, ingress} = ingress()
    config = %{generation: make_ref(), ingress: ingress, store: __MODULE__}
    frame = %{kind: "http.request", key: :router, flags: []}
    Context.push(config, :http, frame, 0)
    token = Context.capture(config)
    assert %{"evidence" => "propagated"} = Context.handoff(config, token, 59_999_999)
    assert Context.handoff(config, token, 60_000_000) == nil
    assert %{"evidence" => "unlinked"} = Context.point(config, :db, 60_000_000)
    assert [{:loss, :db, :context_lost}] == records()
  end

  test "invalid callback and overlapping domain registrations fail before attachment", %{
    opts: opts
  } do
    stop_supervised!(Emitter)

    for invalid <- [[domains: %{@query => "duplicate"}], [repo: :invalid], [mount_stop: nil]] do
      assert {:error, {:emitter_unavailable, _}} =
               start_supervised({Emitter, Keyword.merge(opts, invalid)})
    end

    refute Enum.any?(:telemetry.list_handlers(@query), &(&1.id == {Emitter, :db}))
    assert :ok == Emitter.with_context(nil, &query/0)
    assert records() == []
  end

  test "only exact domain emissions count, including the notify measurement" do
    :telemetry.execute([:example, :changed, :stop], %{}, %{})
    :telemetry.execute([:example, :changed], %{}, %{action: @secret})
    :telemetry.execute([:goodbase, :notifications, :notify, :stop], %{count: 2}, %{count: 3})
    :telemetry.execute([:goodbase, :accounts, :account_created], %{}, %{account_id: @secret})
    :telemetry.execute(@audit, %{}, %{action: @secret})
    assert [custom, notify, account, audit] = Enum.map(events(), & &1["attrs"])
    assert custom == %{"name" => "example.changed"}
    assert notify == %{"name" => "notifications.notify", "count" => 2}
    assert account == %{"name" => "accounts.account_created"}
    assert audit == %{"name" => "audit.logged", "action" => "other"}
  end
end
