defmodule GoodBase.Runtime.HistoryMCPTest do
  use GoodBaseWeb.ConnCase, async: false
  require Logger

  alias GoodBase.Repo
  alias GoodBase.Runtime.{Development, Generation, Identity}
  alias GoodBase.Runtime.History.{Fakes, Store}
  alias GoodBase.Runtime.SettingsSave

  @moduletag :tmp_dir
  setup %{tmp_dir: root} do
    on_exit(fn -> File.rm_rf!(root) end)
    :ok
  end

  @moduletag skip:
               if(System.get_env("GOODBASE_RUNTIME_CLI"),
                 do: false,
                 else: "Set GOODBASE_RUNTIME_CLI to the Linux CLI binary"
               )
  @private "mcp-private-canary"

  defp boot(root, enabled) do
    previous = Application.fetch_env(:goodbase_runtime, :history_enabled)
    Application.put_env(:goodbase_runtime, :history_enabled, enabled)
    [{Generation, slots}] = Development.children()

    case previous do
      {:ok, value} -> Application.put_env(:goodbase_runtime, :history_enabled, value)
      :error -> Application.delete_env(:goodbase_runtime, :history_enabled)
    end

    app = Path.join(root, "app")
    File.mkdir_p!(app)
    for file <- ~w(mix.exs umbrella_apps.exs), do: File.touch!(Path.join(app, file))
    start_supervised!({Generation, Keyword.put(slots, :identity, [{Identity, app_dir: app}])})
    {:ok, id} = Identity.current()
    id.runtime_id
  end

  defp connect_mcp(root, id) do
    port =
      Port.open({:spawn_executable, System.fetch_env!("GOODBASE_RUNTIME_CLI")}, [
        :binary,
        :exit_status,
        {:line, 524_288},
        args: ~w(runtime mcp --worktree #{root} --instance #{id} --allow-observe)
      ])

    init = Fakes.fixture("initialize")
    send_rpc(port, init["initialize"])
    assert receive_rpc(port)["result"]["capabilities"]["tools"] == %{}
    send_rpc(port, init["initialized"])
    send_rpc(port, init["list"])
    tools = Enum.map(receive_rpc(port)["result"]["tools"], & &1["name"])
    assert "logs_search" in tools
    refute "trace_start" in tools
    port
  end

  defp send_rpc(port, msg), do: Port.command(port, [Jason.encode!(msg), "\n"])

  defp receive_rpc(port) do
    assert_receive {^port, {:data, {:eol, line}}}, 4000
    refute line =~ @private
    Jason.decode!(line)
  end

  defp call(port, name, args \\ %{}) do
    send_rpc(port, %{
      jsonrpc: "2.0",
      id: System.unique_integer([:positive]),
      method: "tools/call",
      params: %{name: name, arguments: args}
    })

    result = receive_rpc(port)
    assert is_map(result["result"]["structuredContent"]), inspect(result["error"])
    result["result"]["structuredContent"]
  end

  test "search returns the latest failure and reports overwritten evidence", %{tmp_dir: root} do
    port = connect_mcp(root, boot(root, true))

    row =
      Fakes.fixture("context")["anchor"] |> Map.put("at", DateTime.to_iso8601(DateTime.utc_now()))

    :sys.suspend(Store)

    try do
      for _ <- 1..2048, do: :ok = Store.offer(row)
      Logger.error("last failure")

      :telemetry.execute([:phoenix, :router_dispatch, :exception], %{duration: 0}, %{
        reason: @private
      })
    after
      :sys.resume(Store)
    end

    logs = call(port, "logs_search", %{source: "logger", pattern: "last failure", limit: 1})
    assert [%{"message" => "last failure"}] = logs["records"]

    assert %{"partial" => true, "overwritten" => count, "dropped" => 0, "gaps" => gaps} =
             logs["coverage"]["logger"]

    assert count >= 1152
    assert "overwritten" in gaps

    assert [%{"fields" => %{"duration_us" => 0}}] =
             call(port, "telemetry_search", %{event: "phoenix.router_dispatch.exception"})[
               "records"
             ]

    Port.close(port)
  end

  test "existing VM permits inspection without granting history", %{tmp_dir: root} do
    id = boot(root, false)
    port = connect_mcp(root, id)
    assert call(port, "runtime_health")["ok"]
    assert call(port, "logs_search")["code"] == "unsupported"
    stop_supervised!(Generation)
    refute boot(root, false) == id
    assert call(port, "runtime_health")["code"] == "stale_instance"
    Port.close(port)
  end

  test "pre-connection records survive grep, lookup and scoped observation", %{tmp_dir: root} do
    id = boot(root, true)
    now = DateTime.utc_now(:microsecond)

    Repo.insert_all(
      GoodBase.DebugLog.Entry,
      [
        %{
          id: Ecto.UUID.generate(),
          event: "example.persisted",
          level: "error",
          correlation_id: "req_7",
          occurred_at: now,
          inserted_at: now,
          data: %{"token" => @private}
        }
      ],
      log: false
    )

    Logger.warning("mcp checkout timeout", correlation_id: "req_7")
    Logger.warning("Authorization: Bearer " <> @private)

    :telemetry.execute([:phoenix, :router_dispatch, :stop], %{duration: 10_000}, %{
      correlation_id: "req_7",
      conn: %{status: 200}
    })

    port = connect_mcp(root, id)
    assert [%{"runtime_id" => ^id}] = call(port, "runtime_discover")["instances"]
    assert length(call(port, "telemetry_events")["data"]["sources"]) == 3

    logs =
      call(port, "logs_search", %{pattern: "checkout.*timeout", regex: true, source: "logger"})

    assert [%{"id" => anchor}] = logs["records"]

    assert call(port, "logs_get", %{source: "logger", id: anchor})["data"]["record"]["id"] ==
             anchor

    assert call(port, "logs_context", %{source: "logger", id: anchor})["data"]["anchor"]["id"] ==
             anchor

    assert [%{"event" => "example.persisted", "fields" => %{}}] =
             call(port, "logs_search", %{source: "debug", event: "example.persisted"})["records"]

    assert [%{"event" => "phoenix.router_dispatch.stop"}] =
             call(port, "telemetry_search", %{event: "phoenix.router_dispatch.stop"})["records"]

    assert length(call(port, "request_timeline", %{correlation_id: "req_7"})["records"]) >= 3

    assert %{"observation_id" => obs} =
             call(port, "observe_start", %{window: true, key: "mcp_test"})["data"]

    meta = %{
      socket: %Phoenix.LiveView.Socket{
        view: GoodBaseWeb.AccountSettingsLive,
        transport_pid: self(),
        root_pid: self()
      },
      event: "save",
      params: %{}
    }

    :telemetry.span([:phoenix, :live_view, :handle_event], meta, fn ->
      for us <- [100, 500, 200] do
        duration = System.convert_time_unit(us, :microsecond, :native)

        :telemetry.execute(
          [:goodbase, :repo, :query],
          %{total_time: duration, query_time: duration},
          %{
            repo: Repo,
            type: :ecto_sql_query,
            result: {:ok, nil},
            query: "SELECT 'mcp-private-canary'",
            stacktrace: []
          }
        )
      end

      {:ok, meta}
    end)

    assert call(port, "observe_stop", %{id: obs})["ok"]
    params = %{observation: obs, snapshot: sealed(port, obs, 80)}
    assert [invocation | _] = call(port, "observe_diagnose", params)["data"]["invocations"]
    focus = Map.put(params, :focus, invocation["event_id"])
    assert [%{"query_us" => 500} | _] = call(port, "queries_slow", focus)["queries"]

    assert [%{"groups" => [%{"count" => 3}]} | _] =
             call(port, "queries_repeated", focus)["owners"]

    assert call(port, "logs_get", %{source: "logger", id: "l_9999999"})["code"] == "not_found"
    Port.close(port)
  end

  describe "connected LiveView" do
    setup :register_and_log_in_user

    test "an MCP recording and CLI diagnosis agree on the same saved change",
         %{tmp_dir: root} = context do
      id = boot(root, true)
      selected = SettingsSave.connect(context)
      port = connect_mcp(root, id)
      selector = Map.merge(selected.selector, %{"key" => "save", "grace_ms" => 50})

      assert %{"observation_id" => obs, "match" => "armed"} =
               call(port, "observe_start", selector)["data"]

      assert %{"observation_id" => ^obs} = call(port, "observe_start", selector)["data"]
      SettingsSave.save(selected)
      assert call(port, "observe_stop", %{id: obs})["ok"]
      revision = sealed(port, obs, 100)
      params = %{observation: obs, snapshot: revision}
      assert [invocation] = call(port, "observe_diagnose", params)["data"]["invocations"]
      event = invocation["event_id"]
      report = call(port, "observe_diagnose", Map.put(params, :focus, event))

      {stdout, 0} =
        System.cmd(
          System.fetch_env!("GOODBASE_RUNTIME_CLI"),
          ~w(runtime diagnose --worktree #{root} --instance #{id} --observation #{obs} --snapshot #{revision} --focus #{event} --json)
        )

      assert report["data"] == Jason.decode!(stdout)["data"]
      assert report["data"]["focus"]["db"]["completions"] > 0
      Port.close(port)
    end
  end

  defp sealed(port, id, n) do
    assert n > 0

    case call(port, "observe_get", %{id: id})["data"] do
      %{"state" => "sealed", "revision" => revision} ->
        revision

      _ ->
        Process.sleep(10)
        sealed(port, id, n - 1)
    end
  end
end
