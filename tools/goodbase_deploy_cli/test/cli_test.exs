defmodule GoodBase.Deploy.CLITest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO
  alias GoodBase.Deploy.{CLI, Fly, Settings, SSH}
  @moduletag :tmp_dir

  setup %{tmp_dir: home} do
    %{
      sources: %{
        env: %{"HOME" => home, "FLY_API_TOKEN" => "token"},
        environments: [
          staging: [provider: :fly],
          production: [provider: :fly],
          onsite: [
            provider: :ssh,
            app: "demo",
            host: "ops@host",
            repository: "registry.test/demo",
            known_hosts: __ENV__.file
          ]
        ],
        fly: %{"fly.toml" => toml("demo"), "fly.staging.toml" => toml("demo-staging")}
      }
    }
  end

  defp toml(app), do: ~s(app = "#{app}"\nprimary_region = "iad"\n)
  defp env(sources, values), do: update_in(sources.env, &Map.merge(&1, values))

  defp stopped(name, sources) do
    assert {:error, message} = Settings.target(name, sources, "abc")
    message
  end

  test "each name selects its own app, key and records", %{sources: sources, tmp_dir: home} do
    keys =
      for {name, app, file} <- [
            {"staging", "demo-staging", "fly.staging.toml"},
            {"production", "demo", "fly.toml"}
          ] do
        assert {:ok, %{key: path, public_key: public, app: ^app}} = Settings.init(name, sources)
        assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
        assert {:ok, Fly.Adapter, t} = Settings.target(name, sources, "abc")
        assert %{app: ^app, fly_config: ^file, environment: ^name, revision: "abc"} = t
        assert t.groups == %{"app" => {:web, ["iad"]}}
        assert t.coordinator == {:local, "#{home}/.local/state/goodbase/deploy/#{app}/#{name}"}
        signature = t.signer.("test")
        public = Base.decode64!(public)
        assert :crypto.verify(:eddsa, :none, "test", signature, [public, :ed25519])
        refute inspect(t) =~ String.trim(File.read!(path))
        public
      end

    assert length(Enum.uniq(keys)) == 2
  end

  test "init keeps an existing key", %{sources: sources} do
    assert {:ok, first} = Settings.init("production", sources)
    assert {:ok, ^first} = Settings.init("production", sources)
  end

  test "init refuses to advertise a different key from the CI signer", %{
    sources: sources,
    tmp_dir: home
  } do
    ci =
      env(sources, %{
        "GOODBASE_DEPLOY_SIGNING_KEY" => Base.encode64(:crypto.strong_rand_bytes(32))
      })

    assert {:error, message} = Settings.init("production", ci)
    assert message =~ "unset GOODBASE_DEPLOY_SIGNING_KEY"
    assert File.ls!(home) == []
  end

  test "SSH settings come from the file and each variable overrides one", %{sources: sources} do
    {:ok, _} = Settings.init("onsite", sources)
    assert {:ok, SSH.Adapter, t} = Settings.target("onsite", sources, "abc")
    assert %{app: "demo", host: "ops@host", port: 22, repository: "registry.test/demo"} = t

    changed = env(sources, %{"GOODBASE_SSH_PORT" => "2222", "GOODBASE_SSH_HOST" => "ci@host"})
    assert {:ok, SSH.Adapter, t} = Settings.target("onsite", changed, "abc")
    assert %{host: "ci@host", port: 2222, repository: "registry.test/demo"} = t
    assert Settings.overrides(changed) == ["GOODBASE_SSH_HOST", "GOODBASE_SSH_PORT"]
  end

  test "CI can supply everything but the name through variables", %{sources: sources} do
    ci =
      env(%{sources | environments: nil}, %{
        "GOODBASE_DEPLOY_PROVIDER" => "fly",
        "GOODBASE_DEPLOY_STATE" => "/ci/state",
        "GOODBASE_DEPLOY_SIGNING_KEY" => Base.encode64(:binary.copy(<<1>>, 32)),
        "GOODBASE_FLY_GROUPS" => ~s({"app":["web","iad"],"worker":["worker","iad","ord"]})
      })

    assert {:ok, Fly.Adapter, t} = Settings.target("production", ci, "abc")
    assert t.coordinator == {:local, "/ci/state"}
    assert t.groups == %{"app" => {:web, ["iad"]}, "worker" => {:worker, ["iad", "ord"]}}
    assert stopped("", ci) =~ "name an environment"
  end

  test "variables never redirect a deployment", %{sources: sources} do
    {:ok, _} = Settings.init("staging", sources)
    production = %{"GOODBASE_DEPLOY_ENVIRONMENT" => "production"}
    assert stopped("staging", env(sources, production)) =~ "command names staging"
    assert stopped("staging", env(sources, %{"GOODBASE_FLY_APP" => "demo"})) =~ "does not match"
    matching = %{"GOODBASE_DEPLOY_ENVIRONMENT" => "staging", "GOODBASE_FLY_APP" => "demo-staging"}

    assert {:ok, _, %{app: "demo-staging"}} =
             Settings.target("staging", env(sources, matching), "")
  end

  test "two environments cannot share a Fly app", %{sources: sources} do
    shared = put_in(sources.fly["fly.staging.toml"], toml("demo"))
    assert stopped("staging", shared) =~ "both use the Fly app demo"
    assert stopped("production", shared) =~ "both use the Fly app demo"

    unlisted = %{shared | environments: [staging: [provider: :fly]]}
    assert stopped("staging", unlisted) =~ "both use the Fly app demo"

    development = [development: [provider: :fly]]
    both = %{sources | environments: development ++ sources.environments}
    assert stopped("development", both) =~ "both use the Fly app demo"
    assert stopped("development", %{sources | environments: development}) =~ "deploy-init"
  end

  test "messages name what is missing", %{sources: sources} do
    assert stopped(nil, sources) =~ "Available: staging, production, onsite"
    assert stopped("prod", sources) =~ "prod is not in app/user_deploy.exs. Available: staging"
    assert stopped("../x", sources) =~ "not a valid environment name"
    assert stopped("production", %{sources | environments: nil}) =~ "user_deploy.exs is missing"
    assert stopped("production", sources) =~ "just deploy-init production"
    assert stopped("production", env(sources, %{"FLY_API_TOKEN" => ""})) =~ "FLY_API_TOKEN"

    assert stopped("production", env(sources, %{"GOODBASE_DEPLOY_SIGNING_KEY" => "short"})) =~
             "Base64 32-byte"

    placeholder = put_in(sources.fly["fly.toml"], toml("your-app-name"))
    assert stopped("production", placeholder) =~ "set your Fly app name in app/fly.toml"

    for {environments, expected} <- [
          {[preview: [provider: :fly]], "app/fly.preview.toml is missing"},
          {[preview: []], "preview needs provider:"},
          {[preview: [provider: :fly, host: "x"]], "unknown setting :host"},
          {[preview: [provider: :ssh]], "set known_hosts:"},
          {%{}, "must return a list"}
        ] do
      assert stopped("preview", %{sources | environments: environments}) =~ expected
    end

    for bad <- ["not-json", ~s({"app":["admin","iad"]}), ~s({"app":["web"]}), "[]"] do
      assert stopped("production", env(sources, %{"GOODBASE_FLY_GROUPS" => bad})) =~ "must look"
    end
  end

  test "status and verification read the original intent without creating a new generation",
       %{sources: sources, tmp_dir: home} do
    {:ok, _} = Settings.init("production", sources)
    {:ok, a, t} = Settings.target("production", sources, "abc")
    t = Map.put(t, :results, %{app: home, source: home, dirty: false})
    assert {:error, :missing} = CLI.execute(["status"], a, t)
    assert {:error, :missing} = CLI.execute(["verify"], a, t)
    assert {:error, :config} = CLI.execute(["unknown"], a, t)
    {:local, dir} = t.coordinator
    refute File.exists?(Path.join(dir, "current.json"))
    assert {:error, :missing} = CLI.execute(["resume", "missing"], a, t)
    assert {:error, :missing} = CLI.execute(["rollback", "missing"], a, t)
  end

  @gf_key "sk_live_goodflows_test_7f3c9a"
  @gf_env %{"GOODFLOWS_URL" => "https://flows.test", "GOODFLOWS_API_KEY" => @gf_key}

  defp with_goodflows(sources, setting) do
    environments =
      for {name, settings} <- sources.environments,
          do: {name, Keyword.put(settings, :goodflows, setting)}

    %{sources | environments: environments}
  end

  test "a goodflows setting reports runs that change the release on both providers", %{
    sources: sources
  } do
    sources = sources |> with_goodflows(project: "demo") |> env(@gf_env)

    for {name, adapter} <- [{"production", Fly.Adapter}, {"onsite", SSH.Adapter}] do
      {:ok, _} = Settings.init(name, sources)
      assert {:ok, ^adapter, t} = Settings.target(name, sources, "abc")
      refute Map.has_key?(t, :report)

      for command <- ["deploy", "resume", "rollback"] do
        assert is_function(CLI.reporting(command, t).report, 1)
      end

      for command <- ["status", "verify"],
          do: refute(Map.has_key?(CLI.reporting(command, t), :report))
    end
  end

  test "the goodflows setting is validated", %{sources: sources} do
    sources = env(sources, @gf_env)
    {:ok, _} = Settings.init("production", sources)

    for {setting, expected} <- [
          {[project: "demo", token: "x"], "unknown key :token"},
          {[url: "https://app.test"], "needs project:"},
          {[project: "../demo"], "needs project:"},
          {[project: "demo", url: "ftp://app.test"], "not an http or https URL"},
          {[project: "demo", url: "https://"], "not an http or https URL"},
          {"demo", "must be a list"}
        ] do
      message = stopped("production", with_goodflows(sources, setting))
      assert message =~ "goodflows: setting of production"
      assert message =~ expected
    end
  end

  test "GoodFlows variables alone never turn reporting on", %{sources: sources} do
    sources = env(sources, Map.put(@gf_env, "GOODFLOWS_PROJECT", "demo"))
    {:ok, _} = Settings.init("production", sources)
    assert {:ok, _, t} = Settings.target("production", sources, "abc")
    refute Map.has_key?(t, :goodflows)
    refute Map.has_key?(CLI.reporting("deploy", t), :report)
  end

  test "a missing GoodFlows key warns and deploys without reporting", %{sources: sources} do
    sources = sources |> with_goodflows(project: "demo") |> env(%{"GOODFLOWS_URL" => "https://f"})
    {:ok, _} = Settings.init("production", sources)
    assert {:ok, _, t} = Settings.target("production", sources, "abc")
    refute Map.has_key?(CLI.reporting("deploy", t), :report)

    assert t.goodflows.warning ==
             "GoodFlows reporting is set for production but GOODFLOWS_API_KEY is not set; " <>
               "deploying without it."
  end

  test "the GoodFlows key never appears in the target or the output", %{sources: sources} do
    sources =
      sources |> with_goodflows(project: "demo", url: "https://app.test") |> env(@gf_env)

    {:ok, _} = Settings.init("production", sources)
    {:ok, _, t} = Settings.target("production", sources, "abc")
    t = CLI.reporting("deploy", t)
    refute inspect(t) =~ @gf_key
    refute inspect(t, limit: :infinity, structs: false) =~ @gf_key

    output = capture_io(:stderr, fn -> CLI.announce("deploy", t, []) end)
    assert output =~ "GoodFlows reporting on (demo)"
    refute output =~ @gf_key
    refute output =~ "flows.test"
    refute capture_io(:stderr, fn -> CLI.announce("status", t, []) end) =~ "GoodFlows"
  end

  test "main's environment read removes the secrets children must not inherit" do
    System.put_env("GOODFLOWS_API_KEY", @gf_key)
    assert %{"GOODFLOWS_API_KEY" => @gf_key} = CLI.take_env()
    assert System.get_env("GOODFLOWS_API_KEY") == nil
  end

  defmodule SetupAdapter do
    @behaviour GoodBase.Deploy.Adapter
    @hash String.duplicate("a", 64)
    def migration_mode, do: :explicit
    def preflight(_, _), do: :ok
    def run(_, _, _), do: :ok
    def rollout(_, _), do: :ok
    def await_ready(_, _), do: :ok

    def prepare(t) do
      {:ok,
       %{
         image: "registry.test/demo@sha256:" <> @hash,
         digest: "sha256:" <> @hash,
         revision: t.revision,
         build_id: "build-1",
         plugin_fingerprint: @hash,
         migration_plan_digest: @hash
       }}
    end

    def status(%{release: r}) do
      m = %{group: :web, state: :running, digest: r.digest, revision: r.revision, checks: :passed}
      {:ok, %{release: r, machines: [m], postdeploy: :ok}}
    end

    def setup_check(_, _) do
      strict = Process.get(:strict, false)

      report = %{
        version: 1,
        mode: "check",
        strict: strict,
        error: nil,
        providers: [%{key: "payments", label: "Payments", steps: []}],
        pending: [%{provider: "payments", step: "prices"}],
        fixes: []
      }

      {:ok, if(strict, do: 1, else: 0), JSON.encode!(report)}
    end
  end

  test "deploy prints the setup line and status shows the stored setup evidence", %{
    sources: sources,
    tmp_dir: home
  } do
    {:ok, _} = Settings.init("production", sources)
    {:ok, _, t} = Settings.target("production", sources, "abc")
    results = %{app: home, source: home, dirty: false}
    t = Map.merge(t, %{provider: :ssh, results: results})

    run = fn args ->
      capture_io(fn -> send(self(), {:code, CLI.output(CLI.execute(args, SetupAdapter, t))}) end)
    end

    err =
      capture_io(:stderr, fn -> assert %{"generation" => 1} = JSON.decode!(run.(["deploy"])) end)

    assert_received {:code, 0}
    assert err =~ "Setup: 1 required step pending: payments/prices. See /admin/setup."

    err =
      capture_io(:stderr, fn ->
        assert %{"setup" => %{"status" => "pending"}} = JSON.decode!(run.(["status"]))
      end)

    assert err =~ "payments/prices"

    Process.put(:strict, true)

    err = capture_io(:stderr, fn -> assert "" = run.(["deploy"]) end)
    assert_received {:code, 1}

    assert err =~ "Setup failed in strict mode: 1 required step pending: payments/prices."
    assert err =~ "strict setup check failed (setup)"
    refute err =~ "blocked"
    refute err =~ "Deployment stopped"
  end

  # Builds and rolls out without a provider, and reports what the build saw
  # in the overlay the release copies.
  defmodule Built do
    @behaviour GoodBase.Deploy.Adapter
    # The target is a Fly one, whose provider runs migrations.
    def migration_mode, do: :provider
    def preflight(_t, _r), do: :ok
    def run(_t, _r, _phase), do: :ok
    def rollout(_t, _r), do: :ok
    def await_ready(_t, _r), do: :ok

    def prepare(t) do
      overlay = Path.join(t.results.app, "rel/overlays/unit_results")
      send(t.owner, {:built, File.ls(overlay)})
      digest = String.duplicate("a", 64)

      {:ok,
       %{
         build_id: "build-1",
         digest: "sha256:" <> digest,
         plugin_fingerprint: String.duplicate("b", 64),
         migration_plan_digest: String.duplicate("c", 64),
         image: "registry.example/demo@sha256:" <> digest,
         revision: t.revision
       }}
    end

    def status(%{release: r}) do
      machine = %{digest: r.digest, revision: r.revision, checks: :passed, state: :running}

      {:ok,
       %{
         release: r,
         postdeploy: :ok,
         machines: [Map.put(machine, :group, :web), Map.put(machine, :group, :worker)]
       }}
    end
  end

  @sha String.duplicate("e5", 20)

  test "a deploy without results succeeds and says so; one with results builds with that file",
       %{sources: sources, tmp_dir: dir} do
    {:ok, _} = Settings.init("production", sources)
    {:ok, _, t} = Settings.target("production", sources, @sha)
    source = Path.join(dir, "results")
    File.mkdir_p!(source)
    t = Map.merge(t, %{owner: self(), results: %{app: dir, source: source, dirty: false}})

    stderr =
      capture_io(:stderr, fn ->
        assert {:ok, %{unit_results: %{included: false, reason: reason}}} =
                 CLI.execute(["deploy"], Built, t)

        assert reason =~ "has no test run of e5e5e5e"
      end)

    assert stderr =~ "Unit results: none shipped, because"
    assert_received {:built, {:error, :enoent}}

    run =
      ~s({"format":1,"commit":"#{@sha}","run_at":"2026-12-26T12:00:00Z","partial":false,"results":[]})

    File.write!(Path.join(source, @sha <> ".json"), run)

    capture_io(:stderr, fn ->
      assert {:ok, %{unit_results: %{included: true}}} = CLI.execute(["deploy"], Built, t)
    end)

    assert_received {:built, {:ok, [name]}}
    assert name == @sha <> ".json"
    refute File.exists?(Path.join(dir, "rel/overlays/unit_results"))
  end
end
