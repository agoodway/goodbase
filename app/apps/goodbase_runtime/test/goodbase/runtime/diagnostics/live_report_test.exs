defmodule GoodBase.Runtime.Diagnostics.LiveReportTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.Contract.Frame
  alias GoodBase.Runtime.Diagnostics
  alias GoodBase.Runtime.Generation
  alias GoodBase.Runtime.Identity
  alias GoodBase.Runtime.Observation
  alias GoodBase.Runtime.Observation.{Cuts, Store}
  alias GoodBase.TestEnv
  alias Phoenix.LiveView.Socket

  @view GoodBaseWeb.AccountSettingsLive
  @root Path.expand("../../../../../../..", __DIR__)
  @path "app/apps/goodbase_web/lib/goodbase_web/live/account_settings_live.ex"

  setup do
    TestEnv.put_env_on_exit(:goodbase_runtime, Diagnostics, [])
  end

  test "live labels are stable within one observation, including volume, repeat and adjacent render groups" do
    assert [source_entries: %{}] = Diagnostics.source_options()
    ctx = recorder()
    assert {:ok, %{equality: true}} = Observation.context(ctx)
    denied = %{ctx | grants: MapSet.new(["observation.v1"])}
    assert {:ok, %{equality: false}} = Observation.context(denied)
    span(:mount, fn -> :ok end)
    a = open(ctx)
    b = open(ctx)
    span(:handle_event, fn -> for i <- 1..20, do: query(rem(i, 2)) end)
    span(:render, fn -> for _ <- 1..3, do: query(3) end)
    committed(29)
    params = seal(ctx, a)
    other = seal(ctx, b)
    assert {:error, :access_denied} = Diagnostics.handle(denied, "diagnose", params)

    assert {:error, :observation_expired_or_unknown} =
             Diagnostics.handle(%{ctx | principal: :same_uid}, "diagnose", params)

    save = invocation(ctx, params)
    focused = Map.put(params, "focus", save["event_id"])
    data = report(ctx, focused)
    assert data == report(ctx, %{focused | "focus" => save["terminal_id"]})
    assert data == report(ctx, %{focused | "focus" => save["root_id"]})
    assert save["finding_ids"] == Enum.map(data["findings"], & &1["id"])
    assert data["metrics"]["db.queries"]["value"] == 20
    assert data["metrics"]["db.repeat"]["value"] == 2
    assert data["metrics"]["db.queries"]["omitted_refs"] == 18
    assert length(data["metrics"]["db.queries"]["refs"]) == 2
    assert data["focus"]["source_gap"] == "source_unavailable"

    assert [%{"relation" => "adjacent", "source_gap" => "source_unavailable"} = render] =
             data["renders"]

    assert render["db"]["completions"] == 3
    assert [owner, ^render] = data["owners"]
    assert Enum.find(data["findings"], &(&1["code"] == "db.volume"))["groups"] == owner["groups"]
    labels = labels(data)
    assert length(labels) == 3

    for finding <- data["findings"], finding["code"] == "db.repeat" do
      assert finding["hypothesis"] == "possible_loop"
      assert finding["fingerprint"] in labels
    end

    second = report(ctx, Map.put(other, "focus", save["event_id"]))
    assert MapSet.disjoint?(MapSet.new(labels), MapSet.new(labels(second)))
    clipped = report(ctx, Map.put(focused, "limit", 1))
    assert clipped["truncated"]
    assert clipped["metrics"] == data["metrics"]
    assert clipped["finding_counts"] == data["finding_counts"]
    assert hd(clipped["owners"])["omitted_groups"] == 1

    restricted = Map.put(ctx, :observation_context, fn _ -> Observation.context(denied) end)
    private = report(restricted, focused)
    assert labels(private) == []
    assert private["metrics"]["db.repeat"]["value"] == nil
    assert private["metrics"]["db.queries"] == data["metrics"]["db.queries"]
    refute Jason.encode!(private) =~ "fingerprint"
  end

  test "capture without equality keeps the scalar measurements" do
    ctx = recorder([])
    params = capture(ctx, [])
    data = report(ctx, params)
    assert data["metrics"]["db.queries"]["value"] == 3
    assert data["metrics"]["db.repeat"]["value"] == nil
    assert labels(data) == []
    refute Jason.encode!(data) =~ "fingerprint"
  end

  test "only a matching trusted build can supply source and callsites on a pinned cut" do
    Code.ensure_loaded!(@view)

    record = %{
      path: @path,
      source_sha256: hash(Path.join(@root, @path)),
      beam_sha256: hash(:code.which(@view))
    }

    configure(record)
    assert [source_entries: %{@view => %{source: {:ok, source}}}] = Diagnostics.source_options()
    {{fun, arity}, line} = Enum.find(source.calls, fn {key, _} -> key == {:handle_event, 3} end)
    ctx = recorder()
    params = capture(ctx, [{@view, fun, arity, [file: @path, line: line]}])
    data = report(ctx, params)
    assert %{"path" => @path, "kind" => "definition"} = data["focus"]["source"]
    assert data["build_id"] == nil
    assert [first, _, _] = data["focus"]["queries"]
    assert first["query_us"] == nil
    assert data["focus"]["db"]["query_us"]["max_event_id"] == nil
    assert first["source"] == %{"path" => @path, "kind" => "callsite", "line" => line}
    clipped = report(ctx, Map.put(params, "limit", 1))
    assert clipped["focus"]["queries"] == [first]
    assert clipped["focus"]["omitted_queries"] == 2
    assert clipped["metrics"] == data["metrics"]
    assert [group] = hd(data["owners"])["groups"]

    assert [%{"path" => @path, "kind" => "callsite", "count" => 3, "line" => ^line}] =
             group["sites"]

    repeat = Enum.find(data["findings"], &(&1["code"] == "db.repeat"))
    assert repeat["sites"] == group["sites"]
    assert %{"kind" => "finding", "id" => repeat["id"]} in data["metrics"]["db.repeat"]["refs"]
    refute Enum.any?(data["coverage"]["gaps"], &(&1["affects"] == ["source"]))
    check_schema(data, group)

    configure(%{record | source_sha256: <<0::256>>})
    stale = report(ctx, params)
    assert Enum.all?(stale["focus"]["queries"], &(&1["source_gap"] == "source_stale"))
    assert stale["focus"]["source_gap"] == "source_stale"

    assert Enum.any?(
             stale["coverage"]["gaps"],
             &(&1["code"] == "source_stale" and &1["affects"] == ["source"])
           )

    assert Enum.find(stale["findings"], &(&1["id"] == repeat["id"]))["missing_sites"] == 3
    assert labels(stale) == labels(data)
    assert stale["metrics"] == data["metrics"]
    refute Jason.encode!(stale) =~ @path
    Application.put_env(:goodbase_runtime, Diagnostics, [])
    hidden = report(ctx, params)
    assert Enum.all?(hidden["focus"]["queries"], &(&1["source_gap"] == "source_unavailable"))
    assert hidden["focus"]["source_gap"] == "source_unavailable"
    refute Jason.encode!(hidden) =~ @path
  end

  defp check_schema(data, group) do
    for path <- [
          "/" <> @path,
          "app/apps/a/lib/../secret.ex",
          "app/apps/a/lib//x.ex",
          "app/apps/a/lib/./x.ex",
          "app/apps/a/lib/x.exs",
          "app/apps/a/lib/x\\y.ex"
        ] do
      refute Diagnostics.valid?("diagnose", put_in(data, ["focus", "source", "path"], path))
    end

    refute Diagnostics.valid?("diagnose", put_in(data, ["focus", "source_gap"], "source_limit"))
    refute Diagnostics.valid?("diagnose", put_in(data, ["focus", "source", "line"], 0))

    for field <- ["sql", "params", "stacktrace", "source_gap"] do
      refute Diagnostics.valid?(
               "diagnose",
               put_in(data, ["focus", "queries", Access.at(0), field], "private")
             )
    end

    for invalid <- [
          Map.put(group, "fingerprint", "q_" <> String.duplicate("F", 32)),
          Map.put(group, "sites", List.duplicate(hd(group["sites"]), 4)),
          Map.put(group, "sites", [Map.put(hd(group["sites"]), "count", 0)]),
          Map.put(group, "raw", "secret")
        ] do
      refute Diagnostics.valid?(
               "diagnose",
               put_in(data, ["owners", Access.at(0), "groups"], [invalid])
             )
    end
  end

  defp configure(record) do
    Application.put_env(:goodbase_runtime, Diagnostics,
      trusted_apps: [:goodbase_web],
      manifest: %{@view => record}
    )
  end

  defp hash(path), do: :crypto.hash(:sha256, File.read!(path))

  defp recorder(options \\ [repo: :local_equality]) do
    opts = options ++ [render: true] ++ Diagnostics.source_options()

    start_supervised!(
      {Generation,
       identity: [{Identity, app_dir: Path.join(@root, "app")}],
       observation: Observation.children(opts)}
    )

    {:ok, identity} = Identity.current()

    %{
      identity: identity,
      profile: :dev_local,
      grants: MapSet.new(["observation.v1", "diagnostics.v1"]),
      principal: :in_vm,
      deadline_ms: System.monotonic_time(:millisecond) + 5000
    }
  end

  defp open(ctx) do
    {:ok, cut} = Observation.context(ctx)

    {:ok, session} =
      Cuts.open(cut, %{selector: :window, ttl_ms: 30_000, grace_ms: 0, retry_digest: nil})

    session.cut.observation_id
  end

  defp capture(ctx, stack) do
    id = open(ctx)
    span(:handle_event, fn -> for _ <- 1..3, do: query(1, stack) end)
    committed(5)
    params = seal(ctx, id)
    Map.put(params, "focus", invocation(ctx, params)["event_id"])
  end

  defp committed(n) do
    send(Store, :drain)
    assert %{latest_seq: ^n} = Store.checkpoint()
  end

  defp seal(ctx, id) do
    {:ok, cut} = Observation.context(ctx)
    {:ok, _} = Cuts.stop(cut, id)
    assert {:ok, pin} = Cuts.sealed_cut(cut, id, nil)
    %{"observation_id" => id, "revision" => pin.id}
  end

  defp invocation(ctx, params) do
    index = report(ctx, params)
    assert index["coverage"]["unattributed_queries"] == 0
    Enum.find(index["invocations"], &(&1["kind"] == "lv.event"))
  end

  defp report(ctx, params) do
    assert {:ok, data, _} = Diagnostics.handle(ctx, "diagnose", params)
    assert Diagnostics.valid?("diagnose", data)
    assert {:ok, frame} = Frame.encode(:response, %{"data" => data})
    assert {:ok, %{"data" => ^data}} = Frame.decode(:response, frame)
    refute frame =~ "secret-canary"
    refute frame =~ @root
    refute frame =~ "query_ids"
    data
  end

  defp labels(data) do
    for owner <- data["owners"], group <- owner["groups"] do
      assert group["fingerprint"] =~ ~r/\Aq_[0-9a-f]{32}\z/
      group["fingerprint"]
    end
  end

  defp span(op, fun) do
    attrs =
      case op do
        :mount -> %{params: %{}, session: %{}, uri: nil}
        :render -> %{force?: false, changed?: true}
        :handle_event -> %{event: "save", params: %{}}
      end

    meta = Map.put(attrs, :socket, %Socket{view: @view, transport_pid: self(), root_pid: self()})
    :telemetry.span([:phoenix, :live_view, op], meta, fn -> {fun.(), meta} end)
  end

  defp query(n, stack \\ []) do
    :telemetry.execute([:goodbase, :repo, :query], %{total_time: 1}, %{
      repo: GoodBase.Repo,
      type: :ecto_sql_query,
      result: {:ok, nil},
      query: "SELECT 'secret-canary-#{n}'",
      stacktrace: stack
    })
  end
end
