defmodule GoodBase.Deploy.CLITest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO
  alias GoodBase.Deploy.{CLI, Fly, SSH}

  @env %{
    "GOODBASE_DEPLOY_PROVIDER" => "fly",
    "GOODBASE_DEPLOY_ENVIRONMENT" => "development",
    "GOODBASE_DEPLOY_STATE" => "/tmp/dev",
    "GOODBASE_DEPLOY_SIGNING_KEY" => Base.encode64(:binary.copy(<<1>>, 32))
  }
  @toml ~s(app = "demo"\nprimary_region = "iad"\n)
  test "defaults to the single Fly process group and configured region" do
    assert {:ok, Fly.Adapter, t} = CLI.target(@env, @toml, "abc")
    assert t.groups == %{"app" => {:web, ["iad"]}}
    assert t.app == "demo"
    assert byte_size(t.signer.("test")) == 64
    refute inspect(t) =~ @env["GOODBASE_DEPLOY_SIGNING_KEY"]
  end

  test "placeholder, arbitrary providers and uncoordinated production fail closed" do
    for env <- [
          Map.delete(@env, "GOODBASE_DEPLOY_PROVIDER"),
          Map.put(@env, "GOODBASE_DEPLOY_PROVIDER", "Arbitrary.Module"),
          Map.put(@env, "GOODBASE_DEPLOY_ENVIRONMENT", "production"),
          Map.delete(@env, "GOODBASE_DEPLOY_SIGNING_KEY")
        ] do
      assert {:error, :config} = CLI.target(env, @toml, "abc")
    end

    assert {:error, :config} =
             CLI.target(@env, String.replace(@toml, "demo", "your-app-name"), "abc")
  end

  test "protected Fly targets must match the selected environment and differ from each other" do
    env =
      Map.merge(@env, %{
        "GOODBASE_DEPLOY_ENVIRONMENT" => "staging",
        "GITHUB_ACTIONS" => "true",
        "GOODBASE_DEPLOY_WORKFLOW" => "workflow",
        "GITHUB_WORKFLOW_REF" => "workflow",
        "GOODBASE_DEPLOY_BUCKET" => "private",
        "GOODBASE_FLY_APP" => "demo-staging"
      })

    configs = %{"production" => @toml, "staging" => String.replace(@toml, "demo", "demo-staging")}

    assert {:ok, Fly.Adapter, %{app: "demo-staging", fly_config: "fly.staging.toml"}} =
             CLI.target(env, configs, "abc")

    prod = %{env | "GOODBASE_DEPLOY_ENVIRONMENT" => "production"}
    assert {:error, :config} = CLI.target(prod, configs, "abc")
    prod = %{prod | "GOODBASE_FLY_APP" => "demo"}

    assert {:ok, Fly.Adapter, %{app: "demo", fly_config: "fly.toml"}} =
             CLI.target(prod, configs, "abc")

    assert {:error, :config} = CLI.target(prod, %{configs | "staging" => @toml}, "abc")
  end

  test "SSH requires explicit host, pinned host keys and registry" do
    env = Map.put(@env, "GOODBASE_DEPLOY_PROVIDER", "ssh")
    assert {:error, :config} = CLI.target(env, "", "abc")

    assert {:ok, SSH.Adapter, %{app: "demo"}} =
             CLI.target(
               Map.merge(env, %{
                 "GOODBASE_SSH_HOST" => "ops@host",
                 "GOODBASE_SSH_KNOWN_HOSTS" => __ENV__.file,
                 "GOODBASE_SSH_REPOSITORY" => "registry.test/demo",
                 "GOODBASE_SSH_APP" => "demo"
               }),
               "",
               "abc"
             )
  end

  test "status and verification read the original intent without creating a new generation", %{
    tmp_dir: dir
  } do
    env = Map.put(@env, "GOODBASE_DEPLOY_STATE", dir)
    {:ok, a, t} = CLI.target(env, @toml, "abc")
    assert {:error, :missing} = CLI.execute(["status"], a, t)
    assert {:error, :missing} = CLI.execute(["verify"], a, t)
    assert {:error, :config} = CLI.execute(["unknown"], a, t)
    refute File.exists?(Path.join(dir, "current.json"))
    assert {:error, :missing} = CLI.execute(["resume", "missing"], a, t)
    assert {:error, :missing} = CLI.execute(["rollback", "missing"], a, t)
  end

  test "GOODBASE_FLY_GROUPS parses valid multi-group JSON and rejects malformed or unknown roles" do
    valid =
      Map.put(@env, "GOODBASE_FLY_GROUPS", ~s({"app":["web","iad"],"worker":["worker","iad"]}))

    assert {:ok, Fly.Adapter, %{groups: groups}} = CLI.target(valid, @toml, "abc")
    assert groups == %{"app" => {:web, ["iad"]}, "worker" => {:worker, ["iad"]}}

    for bad <- ["not-json", ~s({"app":["admin","iad"]}), ~s({"app":["web"]}), "[]"] do
      assert {:error, :config} =
               CLI.target(Map.put(@env, "GOODBASE_FLY_GROUPS", bad), @toml, "abc")
    end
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

  test "deploy prints the setup line and status shows the stored setup evidence", %{tmp_dir: dir} do
    {:ok, _, t} = CLI.target(Map.put(@env, "GOODBASE_DEPLOY_STATE", dir), @toml, "abc")
    t = Map.put(t, :provider, :ssh)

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

  @moduletag :tmp_dir
end
