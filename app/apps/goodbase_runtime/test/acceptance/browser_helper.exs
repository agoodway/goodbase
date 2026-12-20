:test = Mix.env()
"/tmp/gb-browser." <> _ = socket_dir = System.fetch_env!("PGHOST")
true = File.cwd!() == Path.join(socket_dir, "app")
true = File.exists?(Path.join(socket_dir, ".s.PGSQL.5432"))

alias GoodBase.Repo
alias GoodBase.Runtime.Observation.Views.Head
alias GoodBaseWeb.Endpoint

Logger.configure(level: :warning)
repo = Application.fetch_env!(:goodbase, Repo)

Application.put_env(
  :goodbase,
  Repo,
  Keyword.merge(repo, socket_dir: socket_dir, stacktrace: true)
)

Mix.Task.run("ecto.create", ["--quiet"])
Mix.Task.run("ecto.migrate", ["--quiet"])

0 = Tailwind.run(:goodbase_web, [])
0 = Esbuild.run(:goodbase_web, [])

endpoint = Application.fetch_env!(:goodbase_web, Endpoint)

Application.put_env(
  :goodbase_web,
  Endpoint,
  Keyword.merge(endpoint,
    server: true,
    http: [ip: {127, 0, 0, 1}, port: 0],
    url: [host: "127.0.0.1"],
    secret_key_base: Base.encode64(:crypto.strong_rand_bytes(64))
  )
)

head = Application.fetch_env!(:goodbase_web, :root_head)
Application.put_env(:goodbase_web, :root_head, Keyword.put(head, :runtime, {Head, :root_head}))

Mix.Task.reenable("app.start")
Mix.Task.run("app.start")
ExUnit.start()

Code.require_file("workload_adapters_helper.exs", __DIR__)

defmodule GoodBase.Runtime.BrowserAcceptance do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts
  alias GoodBase.Runtime.{Development, Diagnostics, Generation, Identity, WorkloadAdapters}
  alias Plug.Session.COOKIE

  @tag timeout: 180_000
  test "observe a registered browser workload" do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)

    Application.put_env(:goodbase_runtime, Diagnostics, trusted_apps: [:goodbase, :goodbase_web])

    id = System.fetch_env!("GB_WORKLOAD")
    plans = Path.join(__DIR__, "workloads.json") |> File.read!() |> Jason.decode!()
    [plan] = Enum.filter(plans, &(&1["id"] == id))
    %{"view" => view, "event" => event} = plan["root"]

    labels = %{
      {"lv.event", "view"} => MapSet.new([view]),
      {"lv.mount", "view"} => MapSet.new([view]),
      {"lv.render", "view"} => MapSet.new([view]),
      {"lv.event", "event", view} => MapSet.new([event])
    }

    mode = System.fetch_env!("GB_MODE")

    if mode == "trace" do
      Application.put_env(:goodbase_runtime, GoodBase.Runtime.Tracing,
        enabled: true,
        applications: [:goodbase, :goodbase_web]
      )
    end

    [{Generation, slots}] = Development.children(labels)

    start_supervised!(
      {Generation, Keyword.put(slots, :identity, [{Identity, app_dir: File.cwd!()}])}
    )

    {:ok, identity} = Identity.current()
    {:ok, {{127, 0, 0, 1}, port}} = Endpoint.server_info(:http)
    origin = "http://127.0.0.1:#{port}"

    case System.get_env("GB_CAPTURE", "") do
      "" -> concurrent_saves(origin, identity.runtime_id, plan)
      dir when mode == "trace" -> trace(origin, identity.runtime_id, dir, plan)
      dir -> capture(origin, identity.runtime_id, dir, plan)
    end
  end

  defp trials(
         %{"fixture" => fixture, "oracle" => oracle, "driver" => "playwright.v1"},
         delay?,
         origin,
         instance
       ) do
    {setup, seed} = WorkloadAdapters.fixture(fixture)
    check = WorkloadAdapters.oracle(oracle)
    setup.(delay?)

    fn ->
      {%{user: user} = data, private} = seed.()

      browser =
        data
        |> Map.delete(:user)
        |> Map.merge(%{origin: origin, instance: instance, cookie: cookie(user)})

      {browser, fn -> check.(private) end}
    end
  end

  defp concurrent_saves(origin, instance, plan) do
    {fixture, _} = trials(plan, true, origin, instance).()
    run_browser(fixture)

    zones = Repo.query!("SELECT zone FROM saves ORDER BY seq").rows |> List.flatten()
    assert Enum.sort(zones) == ["America/Chicago", "Asia/Tokyo"]
    assert Accounts.get_account(fixture.account).time_zone == List.last(zones)
  end

  defp trace(origin, instance, dir, plan) do
    {fixture, verify} = trials(plan, false, origin, instance).()
    output = Path.join(System.fetch_env!("PGHOST"), "trace.json")
    run_browser(Map.merge(fixture, %{output: output, workload: plan, trace: true}))

    evidence = output |> File.read!() |> Jason.decode!()
    %{"confirmation" => "ok", "trace" => trace, "report" => report} = evidence

    assert verify.() == true
    assert trace["cleanup"] == "confirmed"
    assert trace["coverage"] == "complete_in_scope"
    assert trace["events"] != []
    "sp_" <> _ = span = report["focus"]["span_id"]
    assert Enum.all?(trace["events"], &(&1["overlap_span_id"] == span))

    excluded =
      for %{"code" => "trace_active", "affects" => metrics} <- report["coverage"]["gaps"],
          metric <- metrics,
          do: metric

    assert Enum.sort(excluded) == ["db.total", "live_view.handler"]
    result = Map.merge(evidence, %{"outcome" => "ok", "workload" => plan["id"]})
    File.write!(Path.join(dir, "trace.json"), Jason.encode!(result), [:exclusive])
  end

  defp capture(origin, instance, dir, plan) do
    delay = System.fetch_env!("GB_DELAY")
    assert delay in ["0", "1"]
    assert plan["warmups"] in 0..10 and plan["trials"] in 1..10 and plan["concurrency"] == 1
    trial = trials(plan, delay == "1", origin, instance)

    results =
      for i <- 0..(plan["warmups"] + plan["trials"] - 1) do
        {fixture, verify} = trial.()
        output = Path.join(dir, "diagnosis-#{i}.json")
        run_browser(Map.merge(fixture, %{output: output, workload: plan}))

        %{"observation_id" => id, "confirmation" => confirmation} =
          output |> File.read!() |> Jason.decode!()

        WorkloadAdapters.result(id, confirmation, verify.())
      end

    {samples, outcomes} = results |> Enum.drop(plan["warmups"]) |> Enum.unzip()

    manifest = %{
      schema: "gb.runtime.manifest.v1",
      workload: plan,
      samples: samples
    }

    File.write!(
      Path.join(dir, "fixture.json"),
      Jason.encode!(%{outcomes: outcomes, delay_ms: if(delay == "1", do: 150, else: 0)}),
      [:exclusive]
    )

    freeze(instance, dir, manifest)

    if System.get_env("GB_MODE") == "regression" do
      missing = Path.join(dir, "missing")
      File.mkdir!(missing)
      samples = List.replace_at(manifest.samples, 1, %{observation_id: nil, outcome: "unknown"})
      freeze(instance, missing, %{manifest | samples: samples})
    end
  end

  defp freeze(instance, dir, manifest) do
    path = Path.join(dir, "manifest.json")
    File.write!(path, Jason.encode!(manifest), [:exclusive])

    args = [
      "runtime",
      "verify",
      "freeze",
      "--instance",
      instance,
      "--manifest",
      path,
      "--out",
      Path.join(dir, "run.json"),
      "--json"
    ]

    {response, status} = System.cmd(System.fetch_env!("GOODBASE_RUNTIME_CLI"), args)
    File.write!(Path.join(dir, "freeze.json"), response, [:exclusive])
    assert status == 0, response
    assert Jason.decode!(response)["ok"]
  end

  defp cookie(user) do
    options = Endpoint.session_options()
    conn = %{secret_key_base: Endpoint.config(:secret_key_base)}
    session = %{"user_token" => Accounts.generate_user_session_token(user)}
    value = COOKIE.put(conn, nil, session, COOKIE.init(options))
    %{name: options[:key], value: value}
  end

  defp run_browser(fixture) do
    port =
      Port.open({:spawn_executable, System.find_executable("node")}, [
        :binary,
        :exit_status,
        args: [Path.join(__DIR__, "browser.cjs")]
      ])

    Port.command(port, [Jason.encode!(fixture), "\n"])
    assert_receive {^port, {:exit_status, status}}, 45_000
    assert status == 0
  end
end
