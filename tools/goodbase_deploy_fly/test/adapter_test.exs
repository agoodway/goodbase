defmodule GoodBase.Deploy.Fly.AdapterTest do
  use ExUnit.Case, async: true
  alias GoodBase.Deploy.{Command, Runner}
  alias GoodBase.Deploy.Fly.{Adapter, CLI}
  @manifest ~s({"schemaVersion":2})
  @digest "sha256:" <> Base.encode16(:crypto.hash(:sha256, @manifest), case: :lower)
  @image "registry.fly.io/demo@" <> @digest

  defp fixture(name),
    do:
      File.read!(Path.expand("../../goodbase_deploy/test/fixtures/release/#{name}.json", __DIR__))

  defp report(name, r) do
    JSON.decode!(fixture(name))
    |> Map.merge(Map.new(GoodBase.Deploy.Config.identity(), fn k -> {to_string(k), r[k]} end))
    |> JSON.encode!()
  end

  defp env(r),
    do:
      Map.merge(Command.env(r), %{
        "GOODBASE_DEPLOY_REVISION" => r.revision,
        "GOODBASE_DEPLOY_BUILD_ID" => r.build_id,
        "GOODBASE_DEPLOY_MIGRATION_PLAN_DIGEST" => r.migration_plan_digest
      })

  defp machine(id, group, state, r) do
    %{
      "id" => id,
      "region" => "iad",
      "state" => state,
      "image_ref" => %{
        "digest" => r.digest,
        "registry" => "registry.fly.io",
        "repository" => "demo"
      },
      "config" => %{
        "image" => r.image,
        "metadata" => %{"fly_process_group" => group},
        "env" => env(r)
      },
      "checks" => [%{"name" => "servicecheck-00-http-8080", "status" => "passing"}]
    }
  end

  defp fleet(r),
    do: [
      machine("ab1", "app", "started", r),
      machine("ab2", "worker", "started", r),
      machine("ab3", "app", "stopped", r)
    ]

  defp setup_report(strict, pending) do
    JSON.encode!(%{
      version: 1,
      mode: "check",
      strict: strict,
      error: nil,
      providers: [%{key: "payments", label: "Payments", steps: []}],
      pending: for(s <- pending, do: %{provider: "payments", step: s}),
      fixes: []
    })
  end

  defp ok(value), do: {:ok, 0, JSON.encode!(value)}
  defp remote(code, out), do: ok(%{exit_code: code, stdout: out, stderr: "private"})
  defp arg(args, name), do: Enum.at(args, Enum.find_index(args, &(&1 == name)) + 1)

  defp exec(program, args, ms) when ms > 0 and ms <= 3_600_000 do
    send(self(), {program, args})
    r = Process.get(:release)

    case {program, args} do
      {"fly", ["releases" | _]} ->
        ok([])

      {"fly", ["config", "show" | _]} ->
        ok(%{
          app: "demo",
          kill_timeout: Process.get(:kill_timeout, 300),
          deploy: %{release_command: Process.get(:cmd, "/app/bin/migrate")}
        })

      {"fly", ["deploy" | _]} ->
        if "--push" in args do
          Process.put(
            :build,
            String.replace_prefix(arg(args, "--build-arg"), "GOODBASE_BUILD_ID=", "")
          )
        else
          fields =
            for ["--env", v] <- Enum.chunk_every(args, 2, 1, :discard),
                into: %{},
                do: List.to_tuple(String.split(v, "=", parts: 2))

          Process.put(:release, %{
            r
            | build_id: fields["GOODBASE_DEPLOY_BUILD_ID"],
              deployment_id: fields["GOODBASE_DEPLOY_DEPLOYMENT_ID"],
              generation: String.to_integer(fields["GOODBASE_DEPLOY_GENERATION"])
          })

          Process.put(:done, false)
        end

        {:ok, 0, ""}

      {"curl", _} ->
        Process.get(:manifest, {:ok, 0, @manifest <> "\n200\n" <> @digest})

      {"docker", ["run" | _]} ->
        if List.last(args) == "budget" do
          ok(%{shutdown_ms: Process.get(:target_ms, 0)})
        else
          ok(Map.put(JSON.decode!(fixture("plan")), "build_id", Process.get(:build)))
        end

      {"fly", ["machine", "exec", _, "/app/bin/data-migrations shutdown" | _]} ->
        remote(
          Process.get(:shutdown_exit, 0),
          JSON.encode!(%{shutdown_ms: Process.get(:outgoing_ms, 0)})
        )

      {"fly", ["machine", "list" | _]} ->
        Process.get(:fleet, ok(fleet(r)))

      {"fly", ["machine", "exec", "ab1", "/app/bin/postdeploy " <> _ | _]} ->
        result = Process.delete(:remote) || remote(0, report("success", r))
        Process.put(:done, true)
        result

      {"fly", ["machine", "exec", "ab1", "/app/bin/setup-check --json" | _]} ->
        Process.get(:setup, remote(0, setup_report(false, [])))

      {"fly", ["machine", "exec", "ab1", "/app/bin/data-migrations status" | _]} ->
        remote(
          0,
          JSON.encode!(
            Map.merge(Map.drop(r, [:image, :revision]), %{
              migrate: "ok",
              postdeploy: if(Process.get(:done), do: "ok", else: "pending")
            })
          )
        )
    end
  end

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    r = %{
      environment: "development",
      generation: 42,
      deployment_id: "deploy-42",
      revision: "rev1",
      build_id: "build-42",
      digest: @digest,
      image: @image,
      plugin_fingerprint: String.duplicate("b", 64),
      migration_plan_digest: String.duplicate("c", 64)
    }

    Process.put(:release, r)

    t = %{
      provider: :fly,
      app: "demo",
      environment: r.environment,
      revision: r.revision,
      coordinator: {:local, dir},
      dir: dir,
      groups: %{"app" => {:web, ["iad"]}, "worker" => {:worker, ["iad"]}},
      poll_ms: 0,
      exec: &exec/3
    }

    %{t: t, r: r}
  end

  test "only a verified empty fleet bypasses outgoing observations", %{t: t, r: r} do
    Process.put(:outgoing_ms, 306_500)
    assert {:error, :incompatible} = Adapter.preflight(t, r)
    Process.put(:fleet, ok([]))
    assert :ok = Adapter.preflight(t, r)
    Process.put(:target_ms, 306_500)
    assert {:error, :incompatible} = Adapter.preflight(t, r)
    Process.put(:target_ms, 0)
    Process.put(:fleet, {:ok, 1, "[]"})
    assert {:error, :incompatible} = Adapter.preflight(t, r)
    Process.delete(:fleet)
    Process.put(:outgoing_ms, 0)
    Process.put(:shutdown_exit, 1)
    assert {:error, :incompatible} = Adapter.preflight(t, r)
  end

  test "preflight reads the Go duration flyctl renders for kill_timeout", %{t: t, r: r} do
    Process.put(:kill_timeout, "5m0s")
    assert :ok = Adapter.preflight(t, r)
    assert_received {"docker", ["run" | args]}
    assert "GOODBASE_PROVIDER_CEILING_MS=300000" in args
    Process.put(:kill_timeout, "6m0s")
    assert {:error, :incompatible} = Adapter.preflight(t, r)
  end

  test "kill_timeout accepts integer seconds and whole-second Go durations" do
    assert {:ok, 300} = CLI.kill_timeout_seconds("5m0s")
    assert {:ok, 30} = CLI.kill_timeout_seconds("30s")
    assert {:ok, 3723} = CLI.kill_timeout_seconds("1h2m3s")
    assert {:ok, 300} = CLI.kill_timeout_seconds("5m")
    assert {:ok, 45} = CLI.kill_timeout_seconds(45)

    for bad <- ["", "1.5s", "300", "5s0m", "10ms", "-5s", nil, 5.0],
        do: assert(:error = CLI.kill_timeout_seconds(bad), inspect(bad))
  end

  defp coordinator_release, do: Process.get(:release)

  defp busy_once_executor do
    fn
      "fly", ["machine", "exec", _, "/app/bin/postdeploy " <> _ | _] = args, ms ->
        unless Process.put(:once, true),
          do: Process.put(:remote, remote(75, report("busy", coordinator_release())))

        exec("fly", args, ms)

      p, a, m ->
        exec(p, a, m)
    end
  end

  test "first deploy uses one remote build, pinned plan and release command, retries only busy sync",
       %{t: t, r: r} do
    assert {:ok, release} = Runner.deploy(Adapter, %{t | exec: busy_once_executor()})
    assert release.image == r.image
    assert_received {"fly", ["deploy" | build]}
    assert Enum.all?(~w(--remote-only --build-only --push), &(&1 in build))
    assert arg(build, "--build-arg") == "GOODBASE_BUILD_ID=" <> release.build_id
    assert_received {"docker", ["run" | plan]}
    assert @image in plan and "--pull=always" in plan and "plan" in plan
    assert_received {"fly", ["deploy" | roll]}
    assert arg(roll, "--image") == @image
    refute "--skip-release-command" in roll
    for {k, v} <- env(release), do: assert((k <> "=" <> v) in roll)

    assert_received {"fly", ["machine", "exec", "ab1", "/app/bin/data-migrations shutdown" | _]}

    for _ <- 1..2 do
      assert_received {"fly", ["machine", "exec", "ab1", cmd | flags]}
      assert cmd == Enum.join(["/app/bin/postdeploy" | Command.args(release)], " ")
      assert "--json" in flags
    end

    assert_received {"fly", ["machine", "exec", _, "/app/bin/data-migrations status" | _]}
    refute_received {"fly", ["deploy" | _]}
  end

  defp drain_messages do
    receive do
      msg -> [msg | drain_messages()]
    after
      0 -> []
    end
  end

  test "setup check runs on the verified machine after postdeploy and fails only in strict mode",
       %{t: t} do
    owner = self()
    t = Map.put(t, :report_setup, &send(owner, {:setup, &1["status"]}))

    for {response, result, status} <- [
          {remote(0, setup_report(false, [])), :ok, "ok"},
          {remote(0, "log line\n" <> setup_report(false, ["prices"])), :ok, "pending"},
          {remote(1, setup_report(true, ["prices"])), :error, "failed"},
          {remote(127, ""), :ok, "unavailable"},
          {{:ok, 1, "Error: executable file not found"}, :ok, "unavailable"}
        ] do
      Process.put(:setup, response)
      assert {^result, _} = Runner.deploy(Adapter, t)
      assert_receive {:setup, ^status}
      assert_received {"fly", ["machine", "exec", "ab1", "/app/bin/postdeploy " <> _ | _]}
      assert_received {"fly", ["machine", "exec", "ab1", "/app/bin/setup-check --json" | flags]}
      assert Enum.take(flags, -2) == ["--timeout", "120"]
    end

    Process.put(:setup, remote(1, setup_report(true, ["prices"])))
    assert {:error, :setup} = Runner.deploy(Adapter, t)
  end

  test "coordinator issues postdeploy evidence after fleet verification", %{t: t, r: r} do
    signer = fn message ->
      [phase | _] = JSON.decode!(message)
      send(self(), {:signed, phase})
      :binary.copy(if(phase == "migrate", do: "m", else: "p"), 64)
    end

    signed = Map.put(t, :signer, signer)
    Process.put(:fleet, ok([]))
    assert {:error, :unverified} = Adapter.run(signed, r, :postdeploy)
    refute_received {:signed, _}
    Process.delete(:fleet)
    drain_messages()

    assert {:ok, _} = Runner.deploy(Adapter, signed)
    events = drain_messages()

    migrate_idx = Enum.find_index(events, &(&1 == {:signed, "migrate"}))

    rollout_idx =
      Enum.find_index(events, fn
        {"fly", ["deploy" | args]} -> "--image" in args
        _ -> false
      end)

    post_sign_idx = Enum.find_index(events, &(&1 == {:signed, "postdeploy"}))

    post_exec_idx =
      Enum.find_index(
        events,
        &match?({"fly", ["machine", "exec", "ab1", "/app/bin/postdeploy " <> _ | _]}, &1)
      )

    assert is_integer(migrate_idx) and is_integer(rollout_idx) and migrate_idx < rollout_idx

    assert is_integer(post_sign_idx) and is_integer(post_exec_idx) and
             post_sign_idx < post_exec_idx

    between = Enum.slice(events, rollout_idx + 1, post_sign_idx - rollout_idx - 1)
    assert Enum.any?(between, &match?({"fly", ["machine", "list" | _]}, &1))

    {"fly", ["deploy" | roll]} = Enum.at(events, rollout_idx)

    assert ("GOODBASE_DEPLOY_PROOF=" <> Base.url_encode64(:binary.copy("m", 64), padding: false)) in roll

    {"fly", ["machine", "exec", "ab1", cmd | _]} = Enum.at(events, post_exec_idx)

    assert String.ends_with?(
             cmd,
             "--proof " <> Base.url_encode64(:binary.copy("p", 64), padding: false)
           )
  end

  test "registry missing, missing header, forged body and wrong build fail closed", %{t: t} do
    t = Map.merge(t, %{prior: nil, intent: %{deployment_id: "d"}})

    for response <- ["\n404\n", @manifest <> "\n200\n", "other\n200\n" <> @digest] do
      Process.put(:manifest, {:ok, 0, response})
      assert {:error, _} = Adapter.prepare(t)
    end

    Process.delete(:manifest)

    wrong = fn
      "docker", _, _ -> {:ok, 0, fixture("plan")}
      p, a, m -> exec(p, a, m)
    end

    assert {:error, _} = Adapter.prepare(%{t | exec: wrong})
  end

  test "failed sync resumes by digest even if tag moves, rollback requires explicit compatibility",
       %{t: t, r: r} do
    fail = fn
      "fly", ["machine", "exec", _, "/app/bin/postdeploy " <> _ | _], _ ->
        remote(1, report("blocked", Process.get(:release)))

      p, a, m ->
        exec(p, a, m)
    end

    assert {:error, :blocked} = Runner.deploy(Adapter, %{t | exec: fail})
    assert {:ok, %{deployment_id: id}} = Runner.current_status(Adapter, t, false)
    assert_received {"fly", ["deploy" | _]}
    assert_received {"fly", ["deploy" | _]}

    pinned = fn
      "curl", a, m ->
        if String.ends_with?(List.last(a), @digest),
          do: exec("curl", a, m),
          else: {:ok, 0, "moved"}

      p, a, m ->
        exec(p, a, m)
    end

    assert {:ok, prior} = Runner.resume(Adapter, %{t | exec: pinned}, id)
    refute_received {"fly", ["deploy" | _]}
    rollback = Map.put(t, :rollback, id)
    assert {:error, :incompatible} = Runner.deploy(Adapter, rollback)
    assert {:ok, next} = Runner.deploy(Adapter, Map.put(rollback, :compatible_digest, r.digest))
    assert next.generation > prior.generation and next.image == prior.image
    assert_received {"fly", ["deploy" | args]}
    assert "--image" in args
    refute_received {"fly", ["deploy" | _]}
  end

  test "reject stale workers, sleeping old config, unhealthy checks, missing regions or no web",
       %{t: t, r: r} do
    [web, worker, sleeping] = fleet(r)

    for list <- [
          [],
          [worker, sleeping],
          [web],
          [web, Map.put(worker, "region", "lhr")],
          [web, put_in(worker, ["image_ref", "digest"], "old")],
          [web, worker, put_in(sleeping, ["config", "image"], "old")],
          [put_in(web, ["config", "env", "GOODBASE_DEPLOY_GENERATION"], "1"), worker],
          [%{web | "checks" => []}, worker],
          [web, put_in(worker, ["checks"], [%{"status" => "critical"}])]
        ] do
      Process.put(:fleet, ok(list))
      assert {:error, _} = Adapter.await_ready(t, r)
      assert {:error, _} = Adapter.run(t, r, :postdeploy)
    end

    refute_received {"fly", ["machine", "exec" | _]}
  end

  test "polls until obsolete worker drains", %{t: t, r: r} do
    executor = fn
      "fly", ["machine", "list" | _] = args, ms ->
        if Process.put(:listed, true),
          do: exec("fly", args, ms),
          else: ok([machine("ab4", "worker", "stopping", r) | fleet(r)])

      p, a, m ->
        exec(p, a, m)
    end

    assert :ok = Adapter.await_ready(%{t | exec: executor, poll_ms: 2500}, r)
    assert_received {"fly", ["machine", "list" | _]}
  end

  test "remote exit, identity and omitempty envelope handling despite local zero", %{t: t, r: r} do
    for omitempty <- [
          ok(%{stdout: report("success", r)}),
          ok(%{exit_code: 0, stdout: report("success", r)})
        ] do
      Process.put(:remote, omitempty)
      assert :ok = Adapter.run(t, r, :postdeploy)
    end

    for {response, expected} <- [
          {remote(1, report("blocked", r)), :blocked},
          {ok(%{exit_code: 1, stdout: report("blocked", r)}), :blocked},
          {remote(75, report("busy", r)), :busy},
          {remote(1, report("stale", r)), :stale},
          {remote(0, fixture("malformed")), :unknown},
          {remote(0, report("success", %{r | generation: 2})), :unknown},
          {ok(%{exit_code: 0, stdout: report("success", r), extra: 1}), :unknown},
          {ok(%{exit_code: "0", stdout: report("success", r)}), :unknown},
          {{:ok, 0, "{"}, :unknown},
          {{:ok, 1, ""}, :unknown}
        ] do
      Process.put(:remote, response)
      assert {:error, ^expected} = Adapter.run(t, r, :postdeploy)
    end
  end

  test "reject changed release command and vanished pin", %{t: t, r: r} do
    Process.put(:cmd, "/app/bin/migrate && /app/bin/postdeploy")
    assert {:error, _} = Adapter.rollout(t, r)
    Process.delete(:cmd)
    Process.put(:manifest, {:ok, 0, "\n404\n"})
    assert {:error, :missing_image} = Adapter.status(Map.put(t, :release, r))
    assert {:error, :missing_image} = Adapter.rollout(t, r)
    refute_received {"fly", ["deploy" | _]}
  end

  test "lost response uses durable completion without another send", %{t: t} do
    Process.put(:remote, {:error, :unknown})
    assert {:ok, _} = Runner.deploy(Adapter, t)
    assert_received {"fly", ["machine", "exec", _, "/app/bin/postdeploy " <> _ | _]}
    refute_received {"fly", ["machine", "exec", _, "/app/bin/postdeploy " <> _ | _]}
  end

  test "unconfirmed send cannot be repeated on resume", %{t: t} do
    executor = fn
      "fly", ["machine", "exec", _, "/app/bin/postdeploy " <> _ | _], _ ->
        send(self(), :sent)
        {:error, :unknown}

      p, a, m ->
        exec(p, a, m)
    end

    assert {:error, :unknown} = Runner.deploy(Adapter, %{t | exec: executor})
    assert {:ok, %{deployment_id: id}} = Runner.current_status(Adapter, t, false)
    assert {:error, :unknown} = Runner.resume(Adapter, %{t | exec: executor}, id)

    assert_received :sent
    refute_received :sent
  end

  test "stale durable status cannot finalize a matching fleet", %{t: t, r: r} do
    executor = fn
      "fly", ["machine", "exec", _, "/app/bin/data-migrations status" | _], _ ->
        remote(0, JSON.encode!(Map.merge(r, %{generation: 41, migrate: "ok", postdeploy: "ok"})))

      p, a, m ->
        exec(p, a, m)
    end

    assert {:error, :unknown} = Adapter.status(Map.merge(t, %{exec: executor, release: r}))
  end

  test "missing named and service checks cannot be masked by unrelated passing checks", %{
    t: t,
    r: r
  } do
    [web | rest] = fleet(r)

    for config <- [
          %{"checks" => %{"required" => %{}}},
          %{"services" => [%{"checks" => [%{}, %{}]}]}
        ] do
      partial = update_in(web, ["config"], &Map.merge(&1, config))
      Process.put(:fleet, ok([partial | rest]))
      assert {:error, _} = Adapter.await_ready(t, r)
    end
  end

  test "partial intent and untrusted argv are refused before execution", %{t: t, r: r} do
    for bad <- [
          Map.delete(r, :deployment_id),
          %{r | environment: "other"},
          %{r | deployment_id: "x;bad"},
          %{r | image: "registry.fly.io/other@" <> r.digest}
        ] do
      assert {:error, _} = Adapter.run(t, bad, :postdeploy)
    end

    refute_received {_, _}
  end

  test "resume can start a rollout that failed local validation before dispatch", %{t: t} do
    executor = fn
      "fly", ["config", "show" | _], _ ->
        cmd = if Process.get(:build), do: "/app/bin/wrong", else: "/app/bin/migrate"
        ok(%{app: "demo", kill_timeout: 300, deploy: %{release_command: cmd}})

      p, a, m ->
        exec(p, a, m)
    end

    assert {:error, :failed} = Runner.deploy(Adapter, %{t | exec: executor})

    refute Enum.any?(drain_messages(), fn
             {"fly", ["deploy" | args]} -> "--image" in args
             _ -> false
           end)

    assert {:ok, %{deployment_id: id}} = Runner.current_status(Adapter, t, false)
    assert {:ok, %{deployment_id: ^id}} = Runner.resume(Adapter, t, id)
  end

  test "a newly failed release with untouched prior Machines allows resume, while partial switch stays unknown",
       %{t: t, r: r} do
    prior_release = %{
      r
      | image: "registry.fly.io/demo@sha256:" <> String.duplicate("9", 64),
        digest: "sha256:" <> String.duplicate("9", 64),
        deployment_id: "prior-deploy"
    }

    executor = fn
      "fly", ["releases" | _], _ ->
        if Process.get(:rejected),
          do: ok([%{Version: 1, Status: "failed", ImageRef: @image}]),
          else: ok([])

      "fly", ["deploy" | args] = argv, ms ->
        if "--image" in args do
          Process.put(:rejected, true)
          {:ok, 1, ""}
        else
          exec("fly", argv, ms)
        end

      "fly", ["machine", "list" | _], _ ->
        ok(fleet(prior_release))

      p, a, m ->
        exec(p, a, m)
    end

    assert {:error, :failed} = Runner.deploy(Adapter, %{t | exec: executor})
    assert {:ok, %{deployment_id: id}} = Runner.current_status(Adapter, t, false)
    refute_received {"fly", ["machine", "exec", _, "/app/bin/postdeploy " <> _ | _]}
    assert {:ok, %{deployment_id: ^id}} = Runner.resume(Adapter, t, id)

    Process.delete(:rejected)
    [switched | _] = fleet(r)

    partial_executor = fn
      "fly", ["releases" | _], _ ->
        if Process.get(:rejected),
          do: ok([%{Version: 2, Status: "failed", ImageRef: @image}]),
          else: ok([%{Version: 1, Status: "complete", ImageRef: prior_release.image}])

      "fly", ["deploy" | args] = argv, ms ->
        if "--image" in args do
          Process.put(:rejected, true)
          send(self(), :partial_rollout)
          {:ok, 1, ""}
        else
          exec("fly", argv, ms)
        end

      "fly", ["machine", "list" | _], _ ->
        ok([switched | tl(fleet(prior_release))])

      p, a, m ->
        exec(p, a, m)
    end

    assert {:error, :unknown} = Runner.deploy(Adapter, %{t | exec: partial_executor})
    assert_received :partial_rollout
    refute_received :partial_rollout
  end

  test "failed Fly release with no updated fleet cannot authorize sync or a second rollout", %{
    t: t
  } do
    executor = fn
      "fly", ["deploy" | args] = argv, ms ->
        if "--image" in args do
          send(self(), :rollout)
          {:ok, 1, "release command failed"}
        else
          exec("fly", argv, ms)
        end

      p, a, m ->
        exec(p, a, m)
    end

    t = %{t | exec: executor}
    assert {:error, :unknown} = Runner.deploy(Adapter, t)
    assert {:ok, %{deployment_id: id}} = Runner.current_status(Adapter, t, false)
    assert {:error, :unknown} = Runner.resume(Adapter, t, id)
    assert_received :rollout
    refute_received :rollout
    refute_received {"fly", ["machine", "exec", _, "/app/bin/postdeploy " <> _ | _]}
  end

  test "lost postdeploy distinguishes postdeploy_started false vs true and allows explicit resume",
       %{t: t} do
    for {started, expected} <- [{false, :not_started}, {true, :pending}] do
      status_executor = fn
        "fly", ["machine", "exec", _, "/app/bin/postdeploy " <> _ | _], _ ->
          {:error, :unknown}

        "fly", ["machine", "exec", _, "/app/bin/data-migrations status" | _], _ ->
          rel = coordinator_release()

          remote(
            0,
            JSON.encode!(
              Map.merge(rel, %{
                migrate: "ok",
                postdeploy: "pending",
                postdeploy_started: started
              })
            )
          )

        p, a, m ->
          exec(p, a, m)
      end

      t_run = Map.merge(t, %{exec: status_executor, exec_timeout_seconds: 120})
      assert {:error, :unknown} = Runner.deploy(Adapter, t_run)
      assert {:ok, status} = Runner.current_status(Adapter, t, false)
      release = Map.drop(status, [:receipts, :in_flight, :setup])
      assert {:ok, %{postdeploy: ^expected}} = Adapter.status(Map.put(t_run, :release, release))
      id = status.deployment_id
      assert {:ok, %{deployment_id: ^id}} = Runner.resume(Adapter, t, id)
    end
  end
end
