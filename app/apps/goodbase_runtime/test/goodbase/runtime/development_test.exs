defmodule GoodBase.Runtime.DevelopmentTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime
  alias GoodBase.Runtime.{Development, Generation, Identity, Observation}
  alias GoodBase.Runtime.Observation.Store

  @moduletag :tmp_dir
  @moduletag skip: if(:os.type() != {:unix, :linux}, do: "Linux local sockets", else: false)

  setup %{tmp_dir: root} = tags do
    app = Path.join(root, "app")
    File.mkdir_p!(app)
    for name <- ~w(mix.exs umbrella_apps.exs), do: File.touch!(Path.join(app, name))
    on_exit(fn -> File.rm_rf!(root) end)
    [{Generation, slots}] = Development.children()

    # A VM-wide window would also receive unrelated Repo maintenance queries.
    slots =
      if tags[:domain_window] do
        Keyword.put(slots, :observation, Observation.children(repo: nil))
      else
        slots
      end

    spec = {Generation, Keyword.put(slots, :identity, [{Identity, app_dir: app}])}
    start_supervised!(spec)
    {:ok, identity} = Identity.current()
    %{app: app, spec: spec, id: identity.runtime_id}
  end

  test "a generation owns its process references and revokes them on restart", %{
    spec: spec,
    id: id
  } do
    assert {:ok, %{"runtime_id" => ^id, "data" => data}} = Runtime.request("overview", %{})
    assert data["component_count"] >= 6
    assert Enum.any?(data["capabilities"], &(&1["id"] == "inspection.v1" and &1["enabled"]))

    assert {:ok, %{"data" => %{"process_id" => "pr_" <> _ = handle}}} =
             Runtime.request("component", %{"id" => "core.repo"})

    assert {:ok, %{"data" => %{"process" => %{"process_id" => ^handle}}}} =
             Runtime.request("process", %{"id" => handle})

    stop_supervised!(Generation)
    start_supervised!(spec)

    assert {:error, %{"error" => %{"code" => "stale_instance"}}} =
             Runtime.request("overview", %{}, runtime_id: id)

    assert {:error, %{"error" => %{"code" => "process_gone"}}} =
             Runtime.request("process", %{"id" => handle})
  end

  @tag skip:
         if(System.get_env("GOODBASE_RUNTIME_CLI"),
           do: false,
           else: "Set GOODBASE_RUNTIME_CLI to the Linux CLI binary"
         )
  test "the binary follows a live process, requires an unambiguous VM and rejects stale pins", %{
    app: app,
    id: id,
    spec: spec
  } do
    assert [%{"runtime_id" => ^id}] = cli(app, ~w(discover))["data"]["instances"]
    overview = cli(app, ~w(overview))
    assert overview["runtime_id"] == id
    assert "process" in overview["data"]["operations"]
    assert Enum.any?(cli(app, ~w(components))["data"]["components"], &(&1["id"] == "core.repo"))
    assert "pr_" <> _ = handle = cli(app, ~w(component core.repo))["data"]["process_id"]
    assert Enum.any?(cli(app, ~w(health))["data"]["checks"], &(&1["process_id"] == handle))
    assert cli(app, ["process", handle])["data"]["process"]["component_id"] == "core.repo"
    assert [_ | _] = cli(app, ~w(supervision --root core --depth 1))["data"]["nodes"]
    sample = cli(app, ~w(processes --limit 2))
    assert sample["data"]["returned"] == 2
    assert sample["coverage"]["truncated"]

    with_second_vm(app, fn ->
      assert length(cli(app, ~w(discover))["data"]["instances"]) == 2
      assert cli(app, ~w(overview), 1)["error"]["code"] == "ambiguous_instance"
      assert cli(app, ["overview", "--instance", id])["runtime_id"] == id
    end)

    stop_supervised!(Generation)
    start_supervised!(spec)
    assert cli(app, ["overview", "--instance", id], 1)["error"]["code"] == "stale_instance"
    assert cli(app, ["process", handle], 1)["error"]["code"] == "process_gone"
  end

  @tag skip:
         if(System.get_env("GOODBASE_RUNTIME_CLI"),
           do: false,
           else: "Set GOODBASE_RUNTIME_CLI to the Linux CLI binary"
         )
  @tag :domain_window
  test "the Linux client records a bounded window, pins retry keys and reads a sealed page", %{
    app: app
  } do
    assert "job" in cli(app, ~w(observe status))["data"]["enabled"]
    start = ~w(observe start --window --grace-ms 50 --key cli-save)
    assert %{"observation_id" => id, "state" => "open"} = cli(app, start)["data"]
    assert cli(app, start)["data"]["observation_id"] == id
    assert cli(app, start ++ ~w(--ttl-ms 5000), 1)["error"]["code"] == "key_conflict"

    for _ <- 1..2,
        do:
          :telemetry.execute([:goodbase, :audit, :logged], %{}, %{
            action: "account.settings_updated"
          })

    assert cli(app, ["observe", "stop", id])["data"]["observation_id"] == id
    sealed = await_seal(app, id, 100)
    page = cli(app, ["observe", "events", id, "--limit", "1"])
    assert page["data"]["revision"] == sealed["revision"]
    assert page["coverage"]["truncated"]
    assert is_binary(page["data"]["next_cursor"])
    assert [%{"kind" => "domain.event"}] = page["data"]["events"]

    second =
      cli(app, ["observe", "events", id, "--limit", "1", "--cursor", page["data"]["next_cursor"]])

    refute second["data"]["events"] == page["data"]["events"]
    assert [_ | _] = cli(app, ~w(observe recent --since-ms 5000))["data"]["events"]
  end

  @tag :domain_window
  test "the diagnostic worker can read a full recorder through the public dispatcher" do
    assert {:ok, %{"data" => %{"observation_id" => id}}} =
             Runtime.request("observe.start", %{"window" => true, "grace_ms" => 0})

    for batch <- 1..100 do
      for _ <- 1..100 do
        :telemetry.execute([:goodbase, :audit, :logged], %{}, %{
          action: "account.settings_updated"
        })
      end

      await_commit(batch * 100, 100)
    end

    ref = %{"observation_id" => id}
    assert {:ok, _} = Runtime.request("observe.stop", ref)
    await_revision(ref, 200)

    assert {:ok, %{"data" => report}} = Runtime.request("diagnose", ref, budget_ms: 1000)
    assert report["coverage"]["examined"] == 10_000
    assert report["invocations"] == []

    sample =
      Map.merge(ref, %{
        "root" => %{"view" => "GoodBaseWeb.AccountSettingsLive", "event" => "save"},
        "epoch" => report["epoch"],
        "scan_limit" => 10_000
      })

    assert {:ok, %{"data" => trial}} = Runtime.request("verify.sample", sample)
    assert trial["examined"] == 10_000
    assert trial["revision"] == report["revision"]
    assert is_nil(trial["root_id"])
  end

  defp await_commit(count, attempts) do
    if Store.checkpoint().latest_seq < count do
      assert attempts > 0
      Process.sleep(5)
      await_commit(count, attempts - 1)
    end
  end

  defp await_revision(ref, attempts) do
    assert {:ok, %{"data" => data}} = Runtime.request("observe.get", ref)

    unless data["state"] == "sealed" do
      assert attempts > 0
      Process.sleep(5)
      await_revision(ref, attempts - 1)
    end
  end

  defp await_seal(app, id, attempts) do
    case cli(app, ["observe", "get", id])["data"] do
      %{"state" => "sealed"} = data ->
        data

      %{"state" => "draining"} when attempts > 0 ->
        Process.sleep(10)
        await_seal(app, id, attempts - 1)
    end
  end

  defp cli(app, args, expected \\ 0) do
    {output, status} =
      System.cmd(System.fetch_env!("GOODBASE_RUNTIME_CLI"), ["runtime" | args] ++ ["--json"],
        cd: app,
        env: [{"HOME", nil}],
        stderr_to_stdout: true
      )

    assert status == expected, inspect({args, output})
    Jason.decode!(output)
  end

  defp with_second_vm(app, fun) do
    code = """
    Application.put_env(:goodbase, :active_apps, [:goodbase_runtime])
    {:ok, _} = Application.ensure_all_started(:telemetry)
    [spec] = GoodBase.Runtime.Development.children()
    {:ok, root} = Supervisor.start_link([spec], strategy: :one_for_one)
    {:ok, _} = GoodBase.Runtime.Identity.current()
    IO.puts("ready")
    IO.read(:line)
    Supervisor.stop(root)
    """

    args = [
      "--erl",
      "+S 2:2",
      "-pa",
      Application.app_dir(:jason, "ebin"),
      "-pa",
      Application.app_dir(:telemetry, "ebin"),
      "-pa",
      Application.app_dir(:goodbase_runtime, "ebin"),
      "-e",
      code
    ]

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        cd: app,
        args: args
      ])

    try do
      assert_receive {^port, {:data, "ready\n"}}, 10_000
      fun.()
    after
      Port.command(port, "stop\n")
      assert_receive {^port, {:exit_status, 0}}, 10_000
    end
  end
end
