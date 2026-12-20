defmodule GoodBase.Runtime.LiveVerificationTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Runtime.{Development, Generation, Identity, SettingsSave, Tracing}
  alias GoodBase.Runtime.Observation.Store

  @app Path.expand("../../../../..", __DIR__)
  @manifest Path.expand("../../fixtures/facts/save.manifest.json", __DIR__)
  @moduletag :tmp_dir
  @moduletag skip:
               if(System.get_env("GOODBASE_RUNTIME_CLI"),
                 do: false,
                 else: "Set GOODBASE_RUNTIME_CLI to the Linux CLI binary"
               )
  setup :register_and_log_in_user

  setup %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf!(dir) end)
  end

  test "the CLI captures only the chosen server invocation", context do
    instance = boot()
    selected = SettingsSave.connect(context)
    other = SettingsSave.connect(context)
    id = arm(selected, instance)
    SettingsSave.save(other)
    assert cli(["observe", "get", id], instance)["match"] == "armed"
    SettingsSave.save(selected)
    sealed = finish(instance, id)
    page = cli(["observe", "events", id], instance)
    assert sealed["revision"] == page["revision"]
    assert Enum.all?(page["events"], &(&1["root_id"] == sealed["root_id"]))
    assert Enum.count(page["events"], &(&1["kind"] == "lv.event")) == 2
    assert Enum.any?(page["events"], &(&1["kind"] == "db.query"))
    refute Jason.encode!(page) =~ selected.selector["tab"]
  end

  unless Tracing.Backend.supported?() do
    @tag skip: "Requires OTP trace sessions"
  end

  test "the CLI traces only the selected view and keeps private points out of event pages",
       context do
    old = Application.fetch_env(:goodbase_runtime, Tracing)

    on_exit(fn ->
      case old do
        {:ok, opts} -> Application.put_env(:goodbase_runtime, Tracing, opts)
        :error -> Application.delete_env(:goodbase_runtime, Tracing)
      end
    end)

    Application.put_env(:goodbase_runtime, Tracing,
      enabled: true,
      applications: [:goodbase, :goodbase_web]
    )

    instance = boot()
    selected = SettingsSave.connect(context)
    other = SettingsSave.connect(context)
    id = arm(selected, instance)
    view = cli(["observe", "get", id], instance)["selector"]["view_id"]

    scope = [
      "--observation",
      id,
      "--view",
      view,
      "--mfa",
      "GoodBase.Accounts.update_account_settings/2"
    ]

    assert %{"definitions" => [_]} = cli(["trace", "plan" | scope], instance)
    assert %{"trace_id" => trace} = cli(["trace", "start" | scope], instance)
    assert cli(["trace", "status", trace], instance)["state"] == "active"
    SettingsSave.save(other)
    SettingsSave.save(selected)
    assert cli(["trace", "stop", trace], instance)["cleanup"] == "confirmed"
    assert [%{"kind" => "beam.call"}] = cli(["trace", "read", trace], instance)["events"]
    sealed = finish(instance, id)
    assert sealed["coverage"]["trace"] == "active"
    events = cli(["observe", "events", id], instance)
    refute Jason.encode!(events) =~ trace
    refute Jason.encode!(events) =~ "beam.call"

    traced = freeze(instance, context, "traced", id, sealed, "ok")
    clean = trial(instance, context, "clean")
    policy = Path.join(context.tmp_dir, "timing.json")
    write_policy(policy, "live_view.handler", 0)
    blocked = cli(["verify", "assert", "--run", traced, "--policy", policy], nil, 3)
    assert blocked["status"] == "inconclusive"
    assert Enum.any?(blocked["gaps"], &(&1["code"] == "trace_active"))
    assert cli(["verify", "assert", "--run", clean, "--policy", policy])["status"] == "pass"
  end

  test "offline verification distinguishes a failed save from incomplete query evidence",
       %{tmp_dir: dir} = context do
    baseline = trial(boot(), context, "baseline")
    stop_supervised!(Generation)
    instance = boot()
    candidate = trial(instance, context, "candidate")
    invalid = trial(instance, context, "invalid")
    lost = trial(instance, context, "lost")
    stop_supervised!(Generation)

    policy = Path.join(dir, "policy.json")
    write_policy(policy, "db.queries", 1)

    report =
      cli([
        "verify",
        "compare",
        "--baseline",
        baseline,
        "--candidate",
        candidate,
        "--policy",
        policy
      ])

    assert report["status"] == "pass"
    refute report["baseline"]["runtime_id"] == report["candidate"]["runtime_id"]
    assert [%{"delta" => delta}] = report["checks"]
    assert is_integer(delta)

    failed = cli(["verify", "assert", "--run", invalid, "--policy", policy], nil, 1)
    assert failed["gate"]["candidate"] == "fail"
    assert Enum.any?(failed["gate"]["reasons"], &(&1["code"] == "oracle_failed"))
    missing = cli(["verify", "assert", "--run", lost, "--policy", policy], nil, 3)
    assert missing["status"] == "inconclusive"
    assert Enum.any?(missing["gaps"], &("db.queries" in &1["affects"]))

    write_policy(policy, "db.repeat", 0)
    assert cli(["verify", "assert", "--run", candidate, "--policy", policy])["status"] == "pass"
  end

  defp write_policy(path, metric, limit) do
    File.write!(
      path,
      Jason.encode!(%{
        schema: "gb.runtime.policy.v1",
        checks: [%{id: "evidence", metric: metric, reduce: "max", test: "gte", limit: limit}]
      })
    )
  end

  defp boot do
    [{Generation, slots}] = Development.children()
    start_supervised!({Generation, Keyword.put(slots, :identity, [{Identity, app_dir: @app}])})
    {:ok, identity} = Identity.current()
    identity.runtime_id
  end

  defp arm(%{selector: selector}, instance) do
    args = [
      "observe",
      "start",
      "--tab",
      selector["tab"],
      "--view",
      selector["view"],
      "--event",
      selector["event"],
      "--grace-ms",
      "50",
      "--key",
      Integer.to_string(System.unique_integer([:positive]))
    ]

    cli(args, instance)["observation_id"]
  end

  defp finish(instance, id) do
    cli(["observe", "stop", id], instance)

    Enum.find_value(1..100, fn _ ->
      case cli(["observe", "get", id], instance) do
        %{"state" => "sealed"} = data ->
          data

        %{"state" => "draining"} ->
          Process.sleep(10)
          nil
      end
    end) || flunk("The observation never sealed")
  end

  defp trial(instance, context, name) do
    scenario = SettingsSave.connect(context)
    id = arm(scenario, instance)
    outcome = perform(name, scenario)
    sealed = finish(instance, id)
    freeze(instance, context, name, id, sealed, outcome)
  end

  defp freeze(instance, context, name, id, sealed, outcome) do
    manifest = @manifest |> File.read!() |> Jason.decode!() |> put_in(["workload", "warmups"], 0)
    manifest = Map.put(manifest, "samples", [%{"observation_id" => id, "outcome" => outcome}])
    path = Path.join(context.tmp_dir, name <> ".json")
    run = Path.join(context.tmp_dir, name <> ".run.json")
    File.write!(path, Jason.encode!(manifest))

    assert %{"status" => "frozen"} =
             cli(["verify", "freeze", "--manifest", path, "--out", run], instance)

    assert Bitwise.band(File.stat!(run).mode, 0o777) == 0o600
    assert [%{"revision" => revision}] = Jason.decode!(File.read!(run))["samples"]
    assert revision == sealed["revision"]
    run
  end

  defp perform("invalid", scenario) do
    render_submit(scenario.view, "save", %{"account" => %{"time_zone" => "Mars/Olympus"}})
    assert render(scenario.view) =~ "is not a known time zone"
    assert Accounts.get_account(scenario.account.id).time_zone == "Etc/UTC"
    "failed"
  end

  defp perform(name, scenario) do
    SettingsSave.save(scenario)

    if name == "lost" do
      {:ok, handle} = Store.ingress()
      :ok = Store.record_loss(handle, :db, :ingress_busy)
    end

    "ok"
  end

  defp cli(args, instance \\ nil, expected \\ 0) do
    pin = if instance, do: ["--instance", instance], else: []

    {text, status} =
      System.cmd(
        System.fetch_env!("GOODBASE_RUNTIME_CLI"),
        ["runtime" | args] ++ pin ++ ["--json"],
        cd: @app,
        stderr_to_stdout: true,
        env: [{"MIX_ENV", "test"}, {"ERL_FLAGS", "+S 2:2"}]
      )

    assert status == expected, text
    assert %{"ok" => true, "data" => data} = Jason.decode!(text)
    data
  end
end
