defmodule RunnerTest do
  use ExUnit.Case
  alias GoodBase.Deploy.Command

  test "remote exit and complete final identity must agree" do
    root = "test/fixtures/release/"
    intent = JSON.decode!(File.read!(root <> "intent.json"))

    for {name, code, result} <- [
          {"success", 0, :ok},
          {"empty", 0, :ok},
          {"busy", 75, {:error, :busy}},
          {"blocked", 1, {:error, :blocked}},
          {"stale", 1, {:error, :stale}}
        ] do
      output = "noise\n" <> File.read!(root <> name <> ".json")
      assert Command.result(intent, code, output) == result
      assert Command.result(intent, 99, output) == {:error, :unknown}
    end

    float = File.read!(root <> "success.json") |> JSON.decode!() |> Map.put("generation", 42.0)
    assert Command.result(intent, 0, JSON.encode!(float)) == {:error, :unknown}

    for name <- ~w(wrong_image partial competing malformed transport_loss) do
      assert Command.result(intent, 0, File.read!(root <> name <> ".json")) == {:error, :unknown}
    end
  end

  alias GoodBase.Deploy.Runner
  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    artifact = %{
      build_id: "build-1",
      digest: "sha256:" <> String.duplicate("a", 64),
      plugin_fingerprint: String.duplicate("b", 64),
      migration_plan_digest: String.duplicate("c", 64),
      image: "registry.example/demo@sha256:" <> String.duplicate("a", 64),
      revision: "rev1",
      secret: "SENSITIVE"
    }

    t = %{
      provider: :ssh,
      app: "demo",
      environment: "development",
      revision: "rev1",
      coordinator: {:local, dir},
      artifact: artifact,
      owner: self(),
      respond: fn _, d -> d end
    }

    %{t: t}
  end

  test "verification reads the pinned release without changing state", %{t: t, tmp_dir: dir} do
    assert {:ok, r} = Runner.deploy(Fake, t)
    snapshot = fn -> Map.new(Path.wildcard(dir <> "/**/*.json"), &{&1, File.read!(&1)}) end
    before = snapshot.()
    assert map_size(before) >= 2
    assert {:ok, %{verified: true} = status} = Runner.current_status(Fake, t, true)
    assert status.deployment_id == r.deployment_id
    assert snapshot.() == before
  end

  for {adapter, provider, mode} <- [
        {Fake, :ssh, "explicit"},
        {Provider, :fly, "provider"}
      ] do
    test "checks shutdown before mutation and again on resume #{provider}", %{t: t} do
      adapter = unquote(adapter)
      target = fail(%{t | provider: unquote(provider)}, :preflight, :incompatible)
      assert {:error, :incompatible} = Runner.deploy(adapter, target)
      assert_receive {:preflight, r}
      refute_received {:rollout, _}
      refute_received {:migrate, _}
      assert {:error, :incompatible} = Runner.resume(adapter, target, r.deployment_id)
      assert_receive {:preflight, ^r}
      refute_received {:rollout, _}
      refute_received {:migrate, _}
    end

    test "pinned trace #{provider}", %{t: t} do
      assert {:ok, r} = Runner.deploy(unquote(adapter), %{t | provider: unquote(provider)})
      assert r.generation == 1

      steps = JSON.decode!(File.read!("test/fixtures/traces.json"))[unquote(mode)]

      for name <- steps do
        step = String.to_existing_atom(name)
        assert_receive {^step, value}
        assert value == if(step == :prepare, do: nil, else: r)
      end

      refute_receive _
      refute inspect(r) =~ "SENSITIVE"
    end
  end

  defp setup_target(t, output) do
    owner = self()

    Map.merge(t, %{
      respond: fn s, d -> if s == :setup_check, do: output, else: d end,
      report_setup: &send(owner, {:report_setup, &1})
    })
  end

  test "a passing setup check is reported and stored after postdeploy", %{t: t} do
    assert {:ok, r} = Runner.deploy(Fake, setup_target(t, {:ok, 0, Fake.setup_report()}))
    assert_receive {:postdeploy, ^r}
    assert_receive {:setup_check, ^r}
    assert_receive {:report_setup, %{"status" => "ok", "summary" => summary}}
    assert summary == "Setup: all required steps done (1 provider)."

    assert {:ok, %{setup: %{"status" => "ok", "report" => %{"version" => 1}}}} =
             Runner.current_status(Fake, t, false)
  end

  test "pending steps without strict mode leave a successful deploy successful", %{t: t} do
    out = {:ok, 0, "booting\n" <> Fake.setup_report(false, ~w(prices event_destination))}
    assert {:ok, _} = Runner.deploy(Fake, setup_target(t, out))
    assert_receive {:report_setup, %{"status" => "pending", "summary" => summary}}

    assert summary ==
             "Setup: 2 required steps pending: payments/prices, payments/event_destination. See /admin/setup."

    assert {:ok, %{verified: true, setup: %{"pending" => ["payments/prices", _]}}} =
             Runner.current_status(Fake, t, true)
  end

  test "warns when setup evidence could not be saved without failing the release", %{
    t: t,
    tmp_dir: dir
  } do
    target = setup_target(t, nil)

    respond = fn
      :setup_check, result ->
        for path <- Path.wildcard(Path.join(dir, "*.json")),
            Path.basename(path) != "current.json" do
          File.mkdir!(path <> ".new")
        end

        result

      _, result ->
        result
    end

    assert {:ok, _} = Runner.deploy(Fake, %{target | respond: respond})
    assert_receive {:report_setup, %{"stored" => false, "summary" => summary}}
    assert summary =~ "Setup evidence was not saved"
  end

  test "a strict setup failure is its own result and resume rechecks it", %{t: t} do
    strict = setup_target(t, {:ok, 1, Fake.setup_report(true, ~w(prices))})
    assert {:error, :setup} = Runner.deploy(Fake, strict)
    assert_receive {:postdeploy, r}
    assert_receive {:report_setup, %{"status" => "failed", "strict" => true}}

    assert {:ok, %{receipts: receipts, in_flight: nil, setup: %{"status" => "failed"}}} =
             Runner.current_status(Fake, t, true)

    assert "postdeploy" in receipts
    assert {:error, :setup} = Runner.resume(Fake, strict, r.deployment_id)
    refute_receive {:postdeploy, _}

    assert {:ok, ^r} =
             Runner.resume(Fake, setup_target(t, {:ok, 0, Fake.setup_report()}), r.deployment_id)

    assert {:ok, %{setup: %{"status" => "ok"}}} = Runner.current_status(Fake, t, false)
  end

  test "a setup check that cannot run only warns", %{t: t} do
    for output <- [
          {:ok, 127, "sh: /app/bin/setup-check: not found"},
          {:ok, 1,
           ~s({"version":1,"mode":"check","strict":true,"error":"unknown setup provider x","providers":[],"pending":[],"fixes":[]})},
          {:ok, 1, Fake.setup_report(false, ~w(prices))},
          {:error, :unsupported},
          {:error, :unknown}
        ] do
      assert {:ok, _} = Runner.deploy(Fake, setup_target(t, output))
      assert_receive {:report_setup, %{"status" => "unavailable", "summary" => summary}}
      assert summary =~ "Setup check unavailable"
      assert {:ok, %{setup: %{"status" => "unavailable"}}} = Runner.current_status(Fake, t, true)
    end

    raising = %{t | respond: fn s, d -> if s == :setup_check, do: raise("boom"), else: d end}
    assert {:ok, _} = Runner.deploy(Fake, raising)
  end

  defp report_target(t) do
    owner = self()
    Map.put(t, :report, &send(owner, {:report, &1}))
  end

  defp reports do
    receive do
      {:report, event} -> [event | reports()]
    after
      0 -> []
    end
  end

  test "reports the pinned release and its result once per run", %{t: t} do
    assert {:ok, r} = Runner.deploy(Fake, report_target(t))

    assert [
             %{event: :pinned, release: ^r},
             %{event: :finished, release: ^r, result: :ok}
           ] = reports()

    assert {:ok, status} = Runner.current_status(Fake, t, false)
    assert {status.deployment_id, status.generation} == {r.deployment_id, r.generation}
  end

  test "nothing is reported when no release was pinned", %{t: t} do
    assert {:error, :failed} = Runner.deploy(Fake, report_target(fail(t, :prepare, :failed)))
    image = %{t | artifact: %{t.artifact | image: "latest"}}
    assert {:error, :config} = Runner.deploy(Fake, report_target(image))
    assert {:error, :config} = Runner.deploy(Fake, report_target(%{t | app: "your-app-name"}))
    assert reports() == []
  end

  test "a stopped run reports its error and resume reports the same deployment", %{t: t} do
    assert {:error, :blocked} = Runner.deploy(Fake, report_target(fail(t, :postdeploy, :blocked)))

    assert [
             %{event: :pinned, release: r},
             %{event: :finished, release: r, result: :blocked}
           ] = reports()

    assert {:ok, ^r} = Runner.resume(Fake, report_target(t), r.deployment_id)

    assert [%{event: :pinned, release: ^r}, %{event: :finished, release: ^r, result: :ok}] =
             reports()
  end

  test "a run superseded after pinning reports its release as superseded", %{t: t, tmp_dir: dir} do
    respond = fn
      :rollout, d -> File.write!(Path.join(dir, "current.json"), " ", [:append]) && d
      _, d -> d
    end

    assert {:error, :superseded} = Runner.deploy(Fake, report_target(%{t | respond: respond}))
    assert_receive {:rollout, r}

    assert [%{event: :pinned, release: ^r}, %{event: :finished, release: ^r, result: :superseded}] =
             reports()
  end

  test "a rollback reports a newer generation of the prior revision", %{t: t} do
    assert {:ok, old} = Runner.deploy(Fake, t)
    rev2 = %{t | revision: "rev2", artifact: %{t.artifact | revision: "rev2"}}
    assert {:ok, current} = Runner.deploy(Fake, rev2)

    rollback =
      Map.merge(rev2, %{
        rollback: old.deployment_id,
        artifact: Map.put(t.artifact, :compatible, true)
      })

    assert {:ok, new} = Runner.deploy(Fake, report_target(rollback))

    assert [%{event: :pinned, release: ^new}, %{event: :finished, release: ^new, result: :ok}] =
             reports()

    assert new.generation > current.generation and new.revision == "rev1"
  end

  test "a strict setup failure reports setup as the result", %{t: t} do
    strict = setup_target(t, {:ok, 1, Fake.setup_report(true, ~w(prices))})
    assert {:error, :setup} = Runner.deploy(Fake, report_target(strict))

    assert [%{event: :pinned, release: r}, %{event: :finished, release: r, result: :setup}] =
             reports()
  end

  test "a failing reporter never changes the result or the record", %{t: t, tmp_dir: dir} do
    run = fn name, report ->
      target = Map.merge(t, %{coordinator: {:local, Path.join(dir, name)}, report: report})
      assert {:ok, r} = Runner.deploy(Fake, target)
      assert {:ok, ^r} = Runner.resume(Fake, target, r.deployment_id)
      files = Path.wildcard(Path.join([dir, name, "*.json"]))
      {r, Map.new(files, &{Path.basename(&1), JSON.decode!(File.read!(&1))})}
    end

    control = run.("control", nil)
    assert run.("raising", fn _ -> raise "boom" end) == control
    assert run.("throwing", fn _ -> throw(:boom) end) == control
  end

  test "the finished event is sent after the deploy lock is released", %{t: t} do
    owner = self()

    report = &send(owner, {:seen, &1.event, Runner.current_status(Fake, t, false)})
    assert {:ok, r} = Runner.deploy(Fake, Map.put(t, :report, report))
    assert_received {:seen, :pinned, {:error, :locked}}
    assert_received {:seen, :finished, {:ok, %{deployment_id: id}}}
    assert id == r.deployment_id
  end

  defmodule NoSetup do
    @behaviour GoodBase.Deploy.Adapter
    def migration_mode, do: :explicit
    defdelegate preflight(t, r), to: Fake
    defdelegate prepare(t), to: Fake
    defdelegate rollout(t, r), to: Fake
    defdelegate await_ready(t, r), to: Fake
    defdelegate run(t, r, p), to: Fake
    defdelegate status(t), to: Fake
  end

  test "an adapter without a setup check deploys with a warning", %{t: t} do
    assert {:ok, _} = Runner.deploy(NoSetup, setup_target(t, nil))
    refute_received {:setup_check, _}
    assert_receive {:report_setup, %{"status" => "unavailable", "summary" => summary}}
    assert summary =~ "no setup check"
  end

  defp fail(t, phase, error),
    do: %{t | respond: fn s, d -> if s == phase, do: {:error, error}, else: d end}

  test "failed post resumes without building or rolling out", %{t: t, tmp_dir: dir} do
    assert {:error, :blocked} = Runner.deploy(Fake, fail(t, :postdeploy, :blocked))
    assert_receive {:postdeploy, r}
    assert_receive {:rollout, _}
    assert_receive {:prepare, _}
    assert {:ok, ^r} = Runner.resume(Fake, %{t | artifact: %{}}, r.deployment_id)
    refute_receive {:rollout, _}
    refute_receive {:prepare, _}

    for f <- Path.wildcard(dir <> "/**/*"),
        File.regular?(f),
        do: refute(File.read!(f) =~ "SENSITIVE")

    assert {:ok, %{generation: 2}} = Runner.deploy(Fake, t)
    assert {:error, :superseded} = Runner.resume(Fake, t, r.deployment_id)
  end

  test "explicit failure stops before rollout", %{t: t} do
    assert {:error, :failed} = Runner.deploy(Fake, fail(t, :migrate, "SENSITIVE"))
    refute_receive {:rollout, _}
  end

  test "lost post response reconciles and verifies separately", %{t: t} do
    assert {:ok, _} = Runner.deploy(Fake, fail(t, :postdeploy, :unknown))
    assert_receive {:status, _}
    assert_receive {:status, _}
    assert_receive {:postdeploy, _}
    refute_receive {:postdeploy, _}
  end

  test "lost rollout with no evidence stays uncertain across resume", %{t: t} do
    target = %{
      t
      | respond: fn s, d -> if s in [:rollout, :status], do: {:error, :unknown}, else: d end
    }

    assert {:error, :unknown} = Runner.deploy(Fake, target)
    assert_receive {:rollout, r}
    assert {:error, :unknown} = Runner.resume(Fake, target, r.deployment_id)
    refute_receive {:rollout, _}
  end

  test "only bounded transient retries", %{t: t} do
    assert {:error, :busy} = Runner.deploy(Fake, Map.put(fail(t, :migrate, :busy), :retry_ms, 10))
    assert_receive {:migrate, _}
    refute_receive {:rollout, _}
  end

  test "all machine configurations and current post receipt required", %{t: t} do
    for change <-
          [
            fn o -> %{o | machines: []} end,
            fn o -> %{o | postdeploy: :pending} end,
            fn o -> %{o | release: %{o.release | generation: 99}} end
          ] ++
            for(
              i <- 0..2,
              key <- [:digest, :revision, :checks],
              do: fn o ->
                Map.update!(
                  o,
                  :machines,
                  &List.update_at(&1, i, fn m -> Map.put(m, key, nil) end)
                )
              end
            ) do
      assert {:error, _} =
               Runner.deploy(Fake, %{
                 t
                 | respond: fn
                     :status, {:ok, o} -> {:ok, change.(o)}
                     _, d -> d
                   end
               })
    end
  end

  test "reject invalid config, mutable images and incomplete plans", %{t: t} do
    for target <- [
          %{t | app: "your-app-name"},
          %{t | provider: :other},
          %{t | artifact: %{t.artifact | image: "latest"}},
          %{t | artifact: Map.delete(t.artifact, :migration_plan_digest)}
        ] do
      assert {:error, _} = Runner.deploy(Fake, target)
    end

    refute_receive {:rollout, _}
  end

  test "a second process cannot resume while lock held", %{t: t} do
    task =
      Task.async(fn ->
        Runner.deploy(Fake, %{
          t
          | respond: fn
              :migrate, d ->
                receive do
                  :continue -> d
                end

              _, d ->
                d
            end
        })
      end)

    assert_receive {:migrate, r}, 1000
    assert {:error, :locked} = Runner.resume(Fake, t, r.deployment_id)
    send(task.pid, :continue)
    assert {:ok, ^r} = Task.await(task)
  end

  test "failed preparation keeps the previous release available without reusing generations", %{
    t: t
  } do
    assert {:ok, r} = Runner.deploy(Fake, t)
    assert {:error, :missing} = Runner.deploy(Fake, Map.put(t, :rollback, "missing"))
    assert {:error, :failed} = Runner.deploy(Fake, fail(t, :prepare, :failed))
    assert {:ok, %{generation: 1, verified: true}} = Runner.current_status(Fake, t, true)
    assert {:ok, ^r} = Runner.resume(Fake, t, r.deployment_id)
    assert {:ok, %{generation: 4}} = Runner.deploy(Fake, t)
    assert {:error, :superseded} = Runner.resume(Fake, t, r.deployment_id)
  end

  test "rollback requires pinned compatible history", %{t: t} do
    assert {:ok, r} = Runner.deploy(Fake, t)
    rollback = Map.put(t, :rollback, r.deployment_id)
    assert {:error, _} = Runner.deploy(Fake, rollback)

    assert {:ok, new} =
             Runner.deploy(Fake, %{rollback | artifact: Map.put(t.artifact, :compatible, true)})

    assert new.generation > r.generation and new.image == r.image
  end

  test "commands are literal and bounded" do
    assert {:ok, 0, "$HOME; true"} = Command.exec("printf", ["%s", "$HOME; true"], 1000)
    assert {:error, :unknown} = Command.exec("sleep", ["5"], 20)
  end

  test "missing resume, inaccessible storage and unavailable image stop safely", %{
    t: t,
    tmp_dir: dir
  } do
    assert {:error, :missing} = Runner.resume(Fake, t, "missing")
    File.write!(dir <> "/file", "")
    assert {:error, :storage} = Runner.deploy(Fake, %{t | coordinator: {:local, dir <> "/file"}})
    assert {:ok, r} = Runner.deploy(Fake, t)

    assert {:error, :missing_image} =
             Runner.resume(Fake, fail(t, :status, :missing_image), r.deployment_id)
  end

  test "resume rechecks readiness before post and image before any mutation", %{t: t} do
    assert {:error, :blocked} = Runner.deploy(Fake, fail(t, :postdeploy, :blocked))
    assert_receive {:postdeploy, r}

    assert {:error, :missing_image} =
             Runner.resume(Fake, fail(t, :status, :missing_image), r.deployment_id)

    assert {:error, :blocked} =
             Runner.resume(Fake, fail(t, :await_ready, :blocked), r.deployment_id)

    refute_receive {:postdeploy, _}
  end

  test "transient contention retries once before success", %{t: t} do
    assert {:ok, _} =
             Runner.deploy(Fake, %{
               t
               | respond: fn
                   :migrate, d -> if Process.put(:tried, true), do: d, else: {:error, :busy}
                   _, d -> d
                 end
             })

    assert_receive {:migrate, _}
    assert_receive {:migrate, _}
  end

  test "transport loss with proven non-delivery waits for explicit resume", %{t: t} do
    assert {:error, :unknown} =
             Runner.deploy(Fake, %{
               t
               | respond: fn
                   :rollout, _ ->
                     if Process.put(:sent, true), do: {:error, :blocked}, else: {:error, :unknown}

                   :status, {:ok, o} ->
                     {:ok, Map.put(o, :rollout, :not_started)}

                   _, d ->
                     d
                 end
             })

    assert_receive {:rollout, r}
    refute_receive {:rollout, _}
    assert {:ok, ^r} = Runner.resume(Fake, t, r.deployment_id)
  end

  test "malformed expected and echoed identities never authorize success" do
    r = File.read!("test/fixtures/release/success.json") |> JSON.decode!()

    for {key, value} <- [
          {"generation", 0},
          {"deployment_id", "--bad"},
          {"plugin_fingerprint", "x"},
          {"digest", "latest"}
        ] do
      invalid = Map.put(r, key, value)
      assert Command.result(invalid, 0, JSON.encode!(invalid)) == {:error, :unknown}
    end
  end

  test "only the five frozen fields reach release commands", %{t: t} do
    assert {:ok, r} = Runner.deploy(Fake, t)

    assert Command.args(r) == [
             "--environment",
             "development",
             "--deployment-id",
             r.deployment_id,
             "--generation",
             "1",
             "--digest",
             r.digest,
             "--plugin-fingerprint",
             r.plugin_fingerprint
           ]

    assert Command.env(r) == %{
             "GOODBASE_DEPLOY_ENVIRONMENT" => "development",
             "GOODBASE_DEPLOY_DEPLOYMENT_ID" => r.deployment_id,
             "GOODBASE_DEPLOY_GENERATION" => "1",
             "GOODBASE_DEPLOY_DIGEST" => r.digest,
             "GOODBASE_DEPLOY_PLUGIN_FINGERPRINT" => r.plugin_fingerprint
           }
  end
end
