defmodule GoodBase.Deploy.SSH.AdapterTest do
  use ExUnit.Case
  alias GoodBase.Deploy.SSH.Adapter
  alias GoodBase.Deploy.Runner

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    host = Path.join(dir, "host")
    File.mkdir_p!(host)

    File.write!(
      host <> "/target.json",
      JSON.encode!(%{app: "demo", environment: "development", repository: "registry.test/demo"})
    )

    for f <- ~w(plan intent success busy stale blocked) do
      File.cp!(
        "../goodbase_deploy/test/fixtures/release/#{f}.json",
        host <> "/" <> if(f == "intent", do: "intent-template", else: f) <> ".json"
      )
    end

    File.cp!("priv/host.py", host <> "/host.py")
    File.cp!("test/docker", host <> "/docker")
    File.ln_s!("docker", host <> "/traffic")
    File.ln_s!(System.find_executable("python3"), host <> "/python3")
    File.write!(dir <> "/known_hosts", "pinned")

    exec = fn
      "docker",
      [
        "buildx",
        "build",
        "--push",
        "--build-arg",
        "GOODBASE_BUILD_ID=" <> id,
        "--metadata-file",
        file,
        "--tag",
        _,
        "app"
      ],
      _ ->
        hash = Base.encode16(:crypto.hash(:sha256, id), case: :lower)
        File.write!(host <> "/" <> hash, id)
        File.write!(file, JSON.encode!(%{"containerimage.digest" => "sha256:" <> hash}))
        {:ok, 0, ""}

      "ssh", args, ms ->
        assert "StrictHostKeyChecking=yes" in args
        assert ("UserKnownHostsFile=" <> dir <> "/known_hosts") in args
        assert ms > 0
        [cmd, "demo@example.test" | _] = Enum.reverse(args)
        ["goodbase-ssh", payload] = String.split(cmd)

        {out, code} =
          System.cmd("python3", ["host.py", payload],
            cd: host,
            env: [{"PATH", host}]
          )

        if File.exists?(host <> "/disconnect") do
          File.rm!(host <> "/disconnect")
          {:ok, 255, ""}
        else
          {:ok, code, out}
        end
    end

    t = %{
      provider: :ssh,
      app: "demo",
      environment: "development",
      revision: "rev1",
      coordinator: {:local, dir <> "/store"},
      host: "demo@example.test",
      known_hosts: dir <> "/known_hosts",
      repository: "registry.test/demo",
      exec: exec
    }

    t =
      if root = System.get_env("GB_LOOPBACK") do
        File.ln_s!(host, root <> "/host")

        transport = fn
          "ssh", args, ms -> GoodBase.Deploy.Command.exec("ssh", args, ms)
          program, args, ms -> exec.(program, args, ms)
        end

        Map.merge(t, %{
          host: "127.0.0.1",
          port: String.to_integer(System.fetch_env!("PORT")),
          known_hosts: root <> "/known_hosts",
          exec: transport
        })
      else
        t
      end

    traced = fn program, args, ms ->
      if program == "ssh" do
        ["goodbase-ssh", payload] = String.split(List.last(args))
        phase = JSON.decode!(Base.url_decode64!(payload, padding: false))["phase"]
        File.write!(host <> "/trace", phase <> "\n", [:append])
      end

      t.exec.(program, args, ms)
    end

    %{t: %{t | exec: traced}, host: host}
  end

  defp events(h), do: File.read!(h <> "/events") |> String.split()
  defp fault(h, f), do: File.write!(h <> "/fault", f)

  test "rejects an oversized candidate and rechecks every outgoing slot before migration", %{
    t: t,
    host: h
  } do
    fault(h, "over_run")
    assert {:error, _} = Runner.deploy(Adapter, t)
    refute "migrate" in events(h)
    fault(h, "")
    assert {:ok, _} = Runner.deploy(Adapter, t)
    fault(h, "over_exec")
    assert {:error, _} = Runner.deploy(Adapter, %{t | revision: "rev2"})
    assert Enum.count(events(h), &(&1 == "migrate")) == 1
  end

  @tag :loopback
  test "explicit trace with two slots and drain before sync and verified rollback", %{
    t: t,
    host: h
  } do
    t = Map.put(t, :signer, fn message -> :crypto.hash(:sha512, message) end)
    assert {:ok, r} = Runner.deploy(Adapter, t)

    assert String.split(File.read!(h <> "/trace")) ==
             JSON.decode!(File.read!("../goodbase_deploy/test/fixtures/traces.json"))["explicit"]

    if System.get_env("GB_LOOPBACK") do
      assert {:error, :unknown} =
               Adapter.status(
                 Map.merge(t, %{release: r, known_hosts: Path.dirname(h) <> "/known_hosts"})
               )
    end

    assert {:ok, _} = Runner.deploy(Adapter, %{t | revision: "rev2"})

    assert events(h) |> Enum.take(-7) ==
             ~w(prepare migrate rollout drain postdeploy status setup_check)

    assert {:ok, prior} = Runner.deploy(Adapter, Map.put(t, :rollback, r.deployment_id))
    assert prior.image == r.image and prior.generation == 3
    assert {:error, :stale} = Adapter.rollout(t, r)
  end

  test "setup check runs in the pinned image after postdeploy and fails only in strict mode", %{
    t: t,
    host: h
  } do
    owner = self()
    t = Map.put(t, :report_setup, &send(owner, {:setup, &1}))

    for {f, result, status} <- [
          {"", :ok, "ok"},
          {"setup_pending", :ok, "pending"},
          {"setup_strict", :error, "failed"},
          {"setup_missing", :ok, "unavailable"}
        ] do
      fault(h, f)
      assert {^result, _} = Runner.deploy(Adapter, t)
      assert_receive {:setup, %{"status" => ^status} = setup}
      assert Enum.take(events(h), -3) == ~w(postdeploy status setup_check)
      if status == "failed", do: assert(setup["pending"] == ["payments/prices"])
    end

    fault(h, "setup_strict")
    assert {:error, :setup} = Runner.deploy(Adapter, t)

    File.write!(
      h <> "/host.py",
      String.replace(File.read!(h <> "/host.py"), ~s(phase == "setup_check"), ~s(phase == "old"))
    )

    assert {:ok, _} = Runner.deploy(Adapter, t)
    assert_receive {:setup, %{"status" => "unavailable", "summary" => summary}}
    assert summary =~ "does not support"
  end

  test "failed first switch can resume without existing traffic", %{t: t, host: h} do
    fault(h, "switch")
    assert {:error, :failed} = Runner.deploy(Adapter, t)
    refute File.exists?(h <> "/active")
    fault(h, "")
    assert {:ok, %{deployment_id: id}} = Runner.current_status(Adapter, t, false)
    assert {:ok, _} = Runner.resume(Adapter, t, id)
  end

  test "no sync when worker revision drifts and no credit for malformed status", %{t: t, host: h} do
    assert {:ok, r} = Runner.deploy(Adapter, t)
    path = h <> "/gb-blue-worker"
    File.write!(path, String.replace(File.read!(path), "rev1", "rev0"))
    assert {:error, :failed} = Adapter.run(t, r, :postdeploy)
    File.write!(h <> "/ledger", "{}")
    assert {:error, :unknown} = Adapter.status(Map.put(t, :release, r))
    assert Enum.count(events(h), &(&1 == "postdeploy")) == 1
  end

  for reason <- ~w(capacity unhealthy switch drain) do
    @reason reason
    test "fails closed and resumes after #{reason}", %{t: t, host: h} do
      assert {:ok, _} = Runner.deploy(Adapter, t)
      fault(h, @reason)
      assert {:error, _} = Runner.deploy(Adapter, t)
      assert Enum.count(events(h), &(&1 == "postdeploy")) == 1
      unless @reason == "drain", do: assert(File.read!(h <> "/active") == "blue")
      fault(h, "")
      assert {:ok, %{deployment_id: id}} = Runner.current_status(Adapter, t, false)
      assert {:ok, _} = Runner.resume(Adapter, t, id)
      assert File.read!(h <> "/active") == "green"
    end
  end

  for reason <- ~w(first_worker lost_drain) do
    @reason reason
    test "recover interrupted rollout after #{reason}", %{t: t, host: h} do
      if @reason == "lost_drain", do: assert({:ok, _} = Runner.deploy(Adapter, t))
      fault(h, @reason)
      assert {:error, _} = Runner.deploy(Adapter, t)
      fault(h, "")
      assert {:ok, %{deployment_id: id}} = Runner.current_status(Adapter, t, false)
      assert {:ok, _} = Runner.resume(Adapter, t, id)

      assert Enum.count(events(h), &(&1 == "rollout")) ==
               if(@reason == "lost_drain", do: 2, else: 1)
    end
  end

  test "lost postdeploy response uses durable status once", %{t: t, host: h} do
    fault(h, "lost")
    assert {:ok, _} = Runner.deploy(Adapter, t)
    assert Enum.count(events(h), &(&1 == "postdeploy")) == 1
  end

  test "a contradictory ledger cannot verify a successful release", %{t: t, host: h} do
    assert {:ok, r} = Runner.deploy(Adapter, t)
    File.write!(h <> "/ledger", JSON.encode!(Map.put(r, :postdeploy, "ok")))
    assert {:error, :unknown} = Adapter.status(Map.put(t, :release, r))
  end

  test "blocked migration leaves the serving slot alone", %{t: t, host: h} do
    assert {:ok, _} = Runner.deploy(Adapter, t)
    fault(h, "migration")
    assert {:error, :blocked} = Runner.deploy(Adapter, t)
    assert File.read!(h <> "/active") == "blue"
    assert Enum.take(events(h), -2) == ~w(prepare migrate)
  end

  test "host and image checks", %{t: t, host: h} do
    assert {:error, :unsupported} = Adapter.prepare(%{t | host: "bad;host"})
    assert {:ok, r} = Runner.deploy(Adapter, t)
    fault(h, "missing")
    assert {:error, :missing_image} = Adapter.status(Map.put(t, :release, r))
  end

  for {f, error} <- [
        {"blocked", :blocked},
        {"wrong", :unknown}
      ] do
    @fault f
    @error error
    test "remote #{f} is not success", %{t: t, host: h} do
      fault(h, @fault)
      assert {:error, @error} = Runner.deploy(Adapter, Map.put(t, :retry_ms, 0))
    end
  end

  test "rollback rejects incompatible prior image", %{t: t, host: h} do
    assert {:ok, r} = Runner.deploy(Adapter, t)
    fault(h, "incompatible")

    assert {:error, :incompatible} =
             Runner.deploy(Adapter, Map.put(t, :rollback, r.deployment_id))
  end

  test "failed initial rollout allows a subsequent fix deploy without manual cleanup", %{
    t: t,
    host: h
  } do
    fault(h, "switch")
    assert {:error, :failed} = Runner.deploy(Adapter, t)
    fault(h, "")
    assert {:ok, next} = Runner.deploy(Adapter, %{t | revision: "rev2"})
    assert next.generation == 2
    assert File.read!(h <> "/active") == "blue"
  end

  test "containers that are not running after a failed first rollout allow the next deploy", %{
    t: t,
    host: h
  } do
    fault(h, "unhealthy")
    assert {:error, :failed} = Runner.deploy(Adapter, t)
    names = Path.wildcard(h <> "/gb-blue-*")
    assert length(names) == 2

    for {name, state} <- Enum.zip(names, ["exited", "created"]),
        do: File.write!(name, String.replace(File.read!(name), "running", state))

    fault(h, "")
    assert {:ok, _} = Runner.deploy(Adapter, %{t | revision: "rev2"})
    assert File.read!(h <> "/active") == "blue"
  end

  test "transport drop before migrate reaches host.py recovers cleanly on resume", %{
    t: t,
    host: h
  } do
    drop_first_migrate = fn program, args, ms ->
      if program == "ssh" do
        ["goodbase-ssh", payload] = String.split(List.last(args))
        phase = JSON.decode!(Base.url_decode64!(payload, padding: false))["phase"]

        if phase == "migrate" and not Process.put(:dropped_migrate, true) do
          {:ok, 255, ""}
        else
          t.exec.(program, args, ms)
        end
      else
        t.exec.(program, args, ms)
      end
    end

    assert {:error, :unknown} = Runner.deploy(Adapter, %{t | exec: drop_first_migrate})
    refute File.exists?(h <> "/intent.json")
    assert {:ok, %{deployment_id: id}} = Runner.current_status(Adapter, t, false)
    assert {:ok, %{deployment_id: ^id}} = Runner.resume(Adapter, t, id)
  end

  test "lost postdeploy handles postdeploy_started false and true across resume", %{t: t, host: h} do
    for {mode, expected} <- [{"lost_unstarted", :not_started}, {"lost_started", :pending}] do
      fault(h, mode)
      assert {:error, :unknown} = Runner.deploy(Adapter, t)
      fault(h, "")
      assert {:ok, status} = Runner.current_status(Adapter, t, false)
      release = Map.drop(status, [:receipts, :in_flight, :setup])
      assert {:ok, %{postdeploy: ^expected}} = Adapter.status(Map.put(t, :release, release))
      id = status.deployment_id
      assert {:ok, %{deployment_id: ^id}} = Runner.resume(Adapter, t, id)
    end
  end

  test "host.py rejects mismatched target, unsigned production, malformed proofs, injected env/args, and extra slot containers",
       %{host: h} do
    digest = "sha256:" <> String.duplicate("a", 64)
    hash = String.duplicate("b", 64)

    base_release = %{
      "environment" => "development",
      "deployment_id" => "deploy-1",
      "generation" => 1,
      "digest" => digest,
      "plugin_fingerprint" => hash,
      "build_id" => "build-1",
      "migration_plan_digest" => hash,
      "image" => "registry.test/demo@" <> digest,
      "revision" => "rev1"
    }

    base_env = %{
      "GOODBASE_DEPLOY_ENVIRONMENT" => "development",
      "GOODBASE_DEPLOY_DEPLOYMENT_ID" => "deploy-1",
      "GOODBASE_DEPLOY_GENERATION" => "1",
      "GOODBASE_DEPLOY_DIGEST" => digest,
      "GOODBASE_DEPLOY_PLUGIN_FINGERPRINT" => hash
    }

    invoke_host = fn payload ->
      encoded = Base.url_encode64(JSON.encode!(payload), padding: false)
      {out, 0} = System.cmd("python3", ["host.py", encoded], cd: h, env: [{"PATH", h}])
      JSON.decode!(out)
    end

    assert %{"error" => "unsupported"} =
             invoke_host.(%{
               "app" => "wrong-app",
               "phase" => "migrate",
               "release" => base_release,
               "env" => base_env,
               "args" => []
             })

    assert %{"error" => "unsupported"} =
             invoke_host.(%{
               "app" => "demo",
               "phase" => "migrate",
               "release" => Map.put(base_release, "environment", "production"),
               "env" => Map.put(base_env, "GOODBASE_DEPLOY_ENVIRONMENT", "production"),
               "args" => []
             })

    assert %{"error" => "unsupported"} =
             invoke_host.(%{
               "app" => "demo",
               "phase" => "migrate",
               "release" => base_release,
               "env" => Map.put(base_env, "GOODBASE_DEPLOY_PROOF", "short"),
               "args" => []
             })

    assert %{"error" => "unsupported"} =
             invoke_host.(%{
               "app" => "demo",
               "phase" => "migrate",
               "release" => base_release,
               "env" => Map.put(base_env, "EXTRA_INJECTED", "1"),
               "args" => []
             })

    assert %{"error" => "unsupported"} =
             invoke_host.(%{
               "app" => "demo",
               "phase" => "postdeploy",
               "release" => base_release,
               "env" => base_env,
               "args" => ["--environment", "development", "--extra", "bad"]
             })

    assert %{"error" => "stale"} =
             invoke_host.(%{
               "app" => "demo",
               "phase" => "rollout",
               "release" => base_release,
               "env" => base_env,
               "args" => []
             })

    File.write!(
      h <> "/target.json",
      JSON.encode!(%{app: "demo", environment: "production", repository: "registry.test/demo"})
    )

    assert %{"error" => "unsupported"} =
             invoke_host.(%{
               "app" => "demo",
               "phase" => "migrate",
               "release" => Map.put(base_release, "environment", "production"),
               "env" => Map.put(base_env, "GOODBASE_DEPLOY_ENVIRONMENT", "production"),
               "args" => []
             })

    File.write!(
      h <> "/target.json",
      JSON.encode!(%{app: "demo", environment: "development", repository: "registry.test/demo"})
    )

    File.write!(h <> "/intent.json", JSON.encode!(base_release))
    File.write!(h <> "/gb-rogue-web", "{}")

    assert %{"error" => "unsupported"} =
             invoke_host.(%{
               "app" => "demo",
               "phase" => "rollout",
               "release" => base_release,
               "env" => base_env,
               "args" => []
             })
  end
end
