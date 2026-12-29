defmodule GoodBase.Runtime.Diagnostics.EnrichmentTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias DBConnection.ConnectionPool
  alias Ecto.Repo.Registry
  alias GoodBase.Repo
  alias GoodBase.Runtime.Diagnostics.Enrichment
  alias GoodBase.Runtime.Diagnostics.Enrichment.Sources
  alias GoodBase.Runtime.Observation.{Cuts, Emitter, Jobs, Store, Views}
  alias GoodBase.Runtime.{SettingsSave, SourceIndex}
  alias Phoenix.LiveView.Socket

  @view GoodBaseWeb.AccountSettingsLive
  @component GoodBaseWeb.AccountUserFormComponent
  @query [:goodbase, :repo, :query]
  @opts %{ttl_ms: 30_000, grace_ms: 50, retry_digest: nil}

  setup :register_and_log_in_user

  describe "development generation" do
    setup {SettingsSave, :start_recorder}

    test "one connected save shares completions across cuts and only the window sees adjacency",
         context do
      selected = SettingsSave.connect(context)
      other = SettingsSave.connect(context)
      handle = Views.handle()
      ctx = reader(handle)
      opts = Map.merge(@opts, %{view: selected.selector["view"], event: "save"})
      assert {:ok, target} = Views.arm(handle, ctx, selected.selector["tab"], opts)
      SettingsSave.save(other)
      window = open(ctx)
      SettingsSave.save(selected)

      {target, rows} = seal(ctx, target)
      {window, all} = seal(ctx, window)
      all = close_render_gap(all, target.cut.match.root_id)
      focus = target.cut.match.root_event_id
      assert :render in target.cut.coverage.enabled
      assert :equality in target.cut.coverage.enabled
      assert :job in target.cut.coverage.enabled
      assert {:ok, save} = Enrichment.reduce(target, rows, focus, equality: true)
      assert {:ok, timeline} = Enrichment.reduce(window, all, focus, equality: true)
      assert save["focus"]["module"] == "GoodBaseWeb.AccountSettingsLive"
      assert save["focus"]["source_gap"] == "source_unavailable"
      assert save["renders"] == []

      assert [%{"relation" => "adjacent", "link_confidence" => "low"} = render] =
               timeline["renders"]

      assert render["view_id"] == save["focus"]["view_id"]
      refute render["root_id"] == save["root_id"]
      assert save["metrics"] == timeline["metrics"]
      assert save["metrics"]["db.queries"]["value"] > 0
      assert save["metrics"]["db.repeat"]["value"] == 0
      assert [owner] = save["owners"]
      assert owner["query_ids"] == hd(timeline["owners"])["query_ids"]
      assert owner["groups"] != []

      refute hd(owner["groups"])["fingerprint"] ==
               hd(hd(timeline["owners"])["groups"])["fingerprint"]

      refute Jason.encode!(timeline) =~ "America/Chicago"

      incomplete = Enum.reject(all, &(&1.payload["event_id"] == render["terminal_id"]))
      assert {:ok, uncertain} = Enrichment.reduce(window, incomplete, focus, equality: true)
      assert uncertain["renders"] == []
      assert uncertain["render_status"] == "unknown"
      assert uncertain["metrics"] == save["metrics"]
    end

    test "connected component save and nested update keep separate span identities", context do
      %{account: account} = SettingsSave.connect(context)
      ctx = reader(Views.handle())
      window = open(ctx)
      {:ok, view, _} = live(context.conn, "/dashboard/accounts/#{account.slug}/users/new")
      view |> element("#account-user-form") |> render_submit(%{"email" => "invalid"})
      {revision, rows} = seal(ctx, window)
      events = Enum.map(rows, & &1.payload)
      start = first(events, "lv.component_event")
      assert start["attrs"]["component"] == "GoodBaseWeb.AccountUserFormComponent"
      assert start["attrs"]["event"] == "save"
      assert start["attrs"]["connected"]

      update =
        events
        |> Enum.filter(
          &(&1["view_id"] == start["view_id"] and
              &1["attrs"]["component"] == start["attrs"]["component"])
        )
        |> first("lv.component_update")

      assert update["attrs"]["component"] == start["attrs"]["component"]
      assert update["view_id"] == start["view_id"]

      assert Enum.any?(
               events,
               &(&1["kind"] == "lv.render" and &1["span_id"] == update["parent_span_id"])
             )

      assert {:ok, result} = Enrichment.reduce(revision, rows, start["event_id"])
      refute Enum.any?(result["renders"], &(&1["relation"] == "adjacent"))
    end

    test "nested render and update queries never inflate a callback or duplicate Repo completions" do
      ctx = reader(Views.handle())
      session = open(ctx)

      assert [:db] ==
               for(%{id: {Emitter, family}} <- :telemetry.list_handlers(@query), do: family)

      span(:handle_event, fn ->
        read()

        span(:render, fn ->
          span(:update, &read/0)
          read()
        end)

        read()
      end)

      {revision, rows} = seal(ctx, session)
      events = Enum.map(rows, & &1.payload)
      assert 4 == Enum.count(events, &(&1["kind"] == "db.query"))
      start = first(events, "lv.event")
      assert {:ok, result} = Enrichment.reduce(revision, rows, start["event_id"], equality: true)
      assert result["metrics"]["db.queries"]["value"] == 2
      assert result["metrics"]["db.repeat"]["value"] == 0
      assert [callback, render, update] = result["owners"]
      assert render["relation"] == "parent"
      assert update["stage"] == "render"
      assert update["path"] == Enum.map([callback, render, update], & &1["span_id"])
      assert Enum.map(result["owners"], & &1["db"]["completions"]) == [2, 1, 1]
      assert is_nil(Emitter.capture_context())
    end

    test "exceptional nested updates unwind both frames before the next read" do
      ctx = reader(Views.handle())
      session = open(ctx)

      assert_raise RuntimeError, "secret-canary", fn ->
        span(:render, fn -> span(:update, fn -> raise "secret-canary" end) end)
      end

      assert is_nil(Emitter.capture_context())
      read()
      {_, rows} = seal(ctx, session)
      events = Enum.map(rows, & &1.payload)

      assert ["lv.component_update", "lv.render"] ==
               for(e <- events, e["phase"] == "exception", do: e["kind"])

      assert [%{"evidence" => "unlinked"}] = Enum.filter(events, &(&1["kind"] == "db.query"))
      refute Jason.encode!(events) =~ "secret-canary"
    end

    test "an intervening point cannot create adjacency" do
      ctx = reader(Views.handle())
      session = open(ctx)
      span(:mount, fn -> :ok end)
      span(:handle_event, &read/0)
      :telemetry.execute([:goodbase, :audit, :logged], %{}, %{action: "account.settings_updated"})
      span(:render, &read/0)
      {revision, rows} = seal(ctx, session)
      start = first(Enum.map(rows, & &1.payload), "lv.event")
      assert {:ok, report} = Enrichment.reduce(revision, rows, start["event_id"])
      assert report["renders"] == []
      assert report["metrics"]["db.queries"]["value"] == 1
    end
  end

  test "oversized statements preserve completion counts without certifying repeat absence" do
    ctx = recorder(%{})
    session = open(ctx)

    span(:handle_event, fn ->
      :telemetry.execute(@query, %{total_time: 1}, %{
        repo: Repo,
        type: :ecto_sql_query,
        result: {:ok, nil},
        query: "SELECT " <> String.duplicate("secret-canary", 2000)
      })
    end)

    {revision, rows} = seal(ctx, session)
    start = first(Enum.map(rows, & &1.payload), "lv.event")
    assert {:ok, report} = Enrichment.reduce(revision, rows, start["event_id"], equality: true)
    assert report["metrics"]["db.queries"]["value"] == 1
    assert report["metrics"]["db.repeat"]["value"] == nil
    refute :erlang.term_to_binary(rows) =~ "secret-canary"
    refute Jason.encode!(report) =~ "secret-canary"
  end

  test "a caller queued on an isolated one-connection pool owns the measured checkout" do
    ctx = recorder(%{})
    repo = start_supervised!({Repo, name: nil, pool: ConnectionPool, pool_size: 1})
    pool = Registry.lookup(repo).pid
    previous = Repo.put_dynamic_repo(repo)
    session = open(ctx)

    waiter =
      Repo.checkout(fn ->
        task =
          Task.async(fn ->
            Repo.put_dynamic_repo(repo)
            span(:handle_event, &read/0)
          end)

        wait_for_queue(pool, 100)
        Process.sleep(15)
        task
      end)

    Task.await(waiter)
    Repo.put_dynamic_repo(previous)
    {revision, rows} = seal(ctx, session)
    start = first(Enum.map(rows, & &1.payload), "lv.event")
    assert {:ok, result} = Enrichment.reduce(revision, rows, start["event_id"])
    assert result["metrics"]["db.queries"]["value"] == 1

    assert %{"max" => wait, "samples" => 1, "max_event_id" => id} =
             result["focus"]["db"]["queue_us"]

    assert wait >= 10_000

    assert Enum.any?(
             result["findings"],
             &(&1["code"] == "db.pool_wait" and &1["evidence"] == [id])
           )
  end

  defp wait_for_queue(pool, attempts) do
    assert attempts > 0

    case DBConnection.get_connection_metrics(pool) do
      [%{checkout_queue_length: 1}] ->
        :ok

      _ ->
        Process.sleep(5)
        wait_for_queue(pool, attempts - 1)
    end
  end

  test "exact SELECTs are a hypothesis, scoped per observation, epoch and permission" do
    ctx = recorder(%{})
    a = open(ctx)
    b = open(ctx)
    span(:handle_event, fn -> for _ <- 1..3, do: read() end)
    {revision, rows} = seal(ctx, a)
    {other, shared} = seal(ctx, b)
    start = first(Enum.map(rows, & &1.payload), "lv.event")["event_id"]
    assert {:ok, report} = Enrichment.reduce(revision, rows, start, equality: true)

    assert {:ok, repeated} =
             Enrichment.reduce(revision, Enum.reverse(rows), start, equality: true)

    assert repeated == report
    assert {:ok, second} = Enrichment.reduce(other, shared, start, equality: true)
    assert report["metrics"]["db.queries"]["value"] == 3
    assert report["metrics"]["db.repeat"]["value"] == 1

    assert %{"hypothesis" => "possible_loop", "count" => 3, "fingerprint" => label} =
             repeat(report)

    assert label =~ ~r/^q_[a-f0-9]{32}$/
    assert label == hd(hd(report["owners"])["groups"])["fingerprint"]
    refute label == repeat(second)["fingerprint"]
    refute Jason.encode!(report) =~ "secret-canary"
    refute Map.has_key?(report["metrics"], "db.n_plus_one")

    assert {:ok, denied} = Enrichment.reduce(revision, rows, start)
    assert denied["metrics"]["db.repeat"]["value"] == nil
    assert denied["metrics"]["db.queries"]["value"] == 3
    assert hd(denied["owners"])["groups"] == []
    refute repeat(denied)

    stop_supervised!(Emitter)
    stop_supervised!(Cuts)
    stop_supervised!(Store)
    refute recorder(%{}).epoch == ctx.epoch
    assert {:ok, stale} = Enrichment.reduce(revision, rows, start, equality: true)
    assert stale == denied
  end

  test "only captured and reverified build locations can appear in a report" do
    index = source_index()
    entries = Sources.prepare(index, ["GoodBaseWeb.AccountSettingsLive"])
    assert Map.has_key?(entries, @view)
    ctx = recorder(entries)
    session = open(ctx)
    span(:handle_event, fn -> for _ <- 1..3, do: query_at_save(entries[@view]) end)
    {revision, rows} = seal(ctx, session)
    id = first(Enum.map(rows, & &1.payload), "lv.event")["event_id"]
    opts = [equality: true, paths: true, source_index: index]
    handler = make_ref()
    :ok = :telemetry.attach(handler, @query, &__MODULE__.observe/4, {self(), handler})
    on_exit(fn -> :telemetry.detach(handler) end)

    # Reduction runs in the caller. Supervised workers may query the repo at any moment.
    assert {:ok, report} = Enrichment.reduce(revision, rows, id, opts)
    Task.async(&read/0) |> Task.await()
    refute_received ^handler
    read()
    assert_received ^handler
    :telemetry.detach(handler)
    assert %{"kind" => "definition", "path" => path, "line" => line} = report["focus"]["source"]
    assert path == index.manifest[@view].path
    assert line > 0
    assert [%{"kind" => "callsite", "path" => ^path, "count" => 3}] = repeat(report)["sites"]
    refute Jason.encode!(report) =~ index.repo_root

    stale = %{index | manifest: %{}}

    assert {:ok, lost} =
             Enrichment.reduce(revision, rows, id, Keyword.put(opts, :source_index, stale))

    assert lost["focus"]["source_gap"] == "source_stale"
    assert lost["metrics"] == report["metrics"]
    assert repeat(lost)["missing_sites"] == 3
    refute Jason.encode!(lost) =~ path

    assert {:ok, hidden} = Enrichment.reduce(revision, rows, id, Keyword.delete(opts, :paths))
    refute Jason.encode!(hidden) =~ path
    assert hidden["metrics"] == report["metrics"]
  end

  @doc false
  def observe(_, _, _, {owner, handler}), do: if(self() == owner, do: send(owner, handler))

  defp source_index do
    Code.ensure_loaded!(@view)
    root = Path.expand("../../../../../../..", __DIR__)
    path = "app/apps/goodbase_web/lib/goodbase_web/live/account_settings_live.ex"
    beam = List.to_string(:code.which(@view))
    record = %{path: path, source_sha256: hash(Path.join(root, path)), beam_sha256: hash(beam)}

    SourceIndex.new(
      repo_root: root,
      build_root: Path.expand("../../..", Path.dirname(beam)),
      selected_apps: [:goodbase_web],
      trusted_apps: [:goodbase_web],
      manifest: %{@view => record}
    )
  end

  defp hash(path), do: :crypto.hash(:sha256, File.read!(path))

  defp query_at_save(%{source: {:ok, source}}) do
    {{fun, arity}, line} = Enum.find(source.calls, fn {key, _} -> key == {:handle_event, 3} end)
    frame = {@view, fun, arity, [file: source.path, line: line]}

    :telemetry.execute(@query, %{total_time: 1}, %{
      repo: Repo,
      type: :ecto_sql_query,
      result: {:ok, nil},
      query: "SELECT 'secret-canary'",
      stacktrace: [{@view, fun, ["secret-canary"], []}, frame]
    })
  end

  defp recorder(entries) do
    start_supervised!(Store)

    start_supervised!(
      {Emitter,
       store: Store,
       jobs: Jobs.callback(),
       render: true,
       repo: :local_equality,
       labels: %{{"db.query", "repo"} => MapSet.new(["GoodBase.Repo"])},
       source_entries: entries}
    )

    runtime = "ri_" <> String.duplicate("1", 32)

    start_supervised!(
      {Cuts, runtime_id: runtime, store: Store, enabled: Emitter.health().enabled}
    )

    reader(%{runtime_id: runtime, epoch: Store.checkpoint().epoch})
  end

  defp reader(handle),
    do: %{
      runtime_id: handle.runtime_id,
      epoch: handle.epoch,
      principal: "local",
      deadline_us: 60_000_000
    }

  defp open(ctx) do
    assert {:ok, session} = Cuts.open(ctx, Map.put(@opts, :selector, :window))
    session
  end

  defp seal(ctx, session) do
    id = session.cut.observation_id
    assert {:ok, _} = Cuts.stop(ctx, id)
    revision = await_cut(ctx, id, 100)
    bounds = revision.cut.bounds

    assert {:ok, batch} =
             Store.scan(%{
               epoch: ctx.epoch,
               after_seq: bounds.after_seq,
               through_seq: bounds.through_seq,
               limit: 2000
             })

    {revision, batch.rows}
  end

  defp await_cut(ctx, id, remaining) do
    assert {:ok, session} = Cuts.get(ctx, id)

    if session.cut.state == :sealed do
      assert {:ok, revision} = Cuts.sealed_cut(ctx, id, session.revision)
      revision
    else
      assert remaining > 0
      Process.sleep(10)
      await_cut(ctx, id, remaining - 1)
    end
  end

  # A busy machine can pause the view for longer than the 10 ms adjacency bound, which
  # RelationTest covers. Move what follows the callback up to its end, keeping the order.
  defp close_render_gap(rows, root_id) do
    %{payload: stop} =
      Enum.find(
        rows,
        &match?(%{"root_id" => ^root_id, "kind" => "lv.event", "phase" => "stop"}, &1.payload)
      )

    later? = fn event ->
      event["emitter_id"] == stop["emitter_id"] and emitter_seq(event) > emitter_seq(stop)
    end

    next = rows |> Enum.map(& &1.payload) |> Enum.filter(later?) |> Enum.min_by(&emitter_seq/1)
    gap = next["mono_us"] - stop["mono_us"]

    for row <- rows do
      if later?.(row.payload),
        do: %{row | payload: Map.update!(row.payload, "mono_us", &(&1 - gap))},
        else: row
    end
  end

  defp emitter_seq(event), do: String.to_integer(event["emitter_seq"])

  defp span(op, fun) do
    socket = %Socket{view: @view, transport_pid: self()}

    {type, meta} =
      case op do
        :update -> {:live_component, %{component: @component}}
        :render -> {:live_view, %{force?: false, changed?: true}}
        :mount -> {:live_view, %{params: %{}, session: %{}, uri: nil}}
        :handle_event -> {:live_view, %{event: "save", params: %{}}}
      end

    meta = Map.put(meta, :socket, socket)
    :telemetry.span([:phoenix, type, op], meta, fn -> {fun.(), meta} end)
  end

  defp read, do: Repo.query!("SELECT $1::text", ["secret-canary"], log: false)

  defp first(events, kind),
    do: Enum.find(events, &(&1["kind"] == kind and &1["phase"] == "start"))

  defp repeat(report), do: Enum.find(report["findings"], &(&1["code"] == "db.repeat"))
end
