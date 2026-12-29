defmodule Rehearse do
  alias GoodBase.Deploy.{Command, Config, Evidence, Runner}

  def run do
    "127.0.0.1" = System.fetch_env!("PGHOST")
    true = File.regular?(Path.join(System.tmp_dir!(), "db/postmaster.pid"))
    trace(:fly, GoodBase.Deploy.Fly.Adapter)
    trace(:ssh, GoodBase.Deploy.SSH.Adapter)
  end

  defp trace(provider, adapter) do
    db = "rehearsal_#{provider}"
    {_, 0} = System.cmd("createdb", [db])
    System.put_env("PGDATABASE", db)
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

    System.put_env(%{
      "DATABASE_URL" =>
        "ecto://postgres:#{System.fetch_env!("PGPASSWORD")}@127.0.0.1:#{System.fetch_env!("PGPORT")}/#{db}",
      "GOODBASE_COORDINATED_ENVIRONMENT" => "development",
      "GOODBASE_DEPLOY_PUBLIC_KEY" => Base.encode64(pub),
      "MAILER_ADAPTER" => "disabled",
      "TANGO_ENCRYPTION_KEY" => Base.encode64(:crypto.strong_rand_bytes(32)),
      "SECRET_KEY_BASE" => Base.encode64(:crypto.strong_rand_bytes(64)),
      "GA_API_KEY_SECRET" => "synthetic"
    })

    target = %{
      provider: provider,
      app: "demo",
      environment: "development",
      revision: "first",
      coordinator: {:local, Path.join(System.tmp_dir!(), db)},
      retry_ms: 0,
      poll_ms: 0,
      signer: fn msg -> :crypto.sign(:eddsa, :none, msg, [priv, :ed25519]) end,
      host: "demo",
      known_hosts: __ENV__.file,
      repository: "registry.example/demo",
      groups: %{"web" => {:web, ["iad"]}},
      dir: ".",
      exec: &exec/3
    }

    IO.puts("#{provider} empty catalog and busy lock")
    Process.put(:scenario, :busy)
    {:error, :busy} = Runner.deploy(adapter, target)

    {:ok, %{deployment_id: id, receipts: receipts}} =
      Runner.current_status(adapter, target, false)

    true =
      receipts ==
        if(provider == :fly, do: ~w(rollout await_ready), else: ~w(migrate rollout await_ready))

    Process.put(:scenario, :normal)
    {:ok, first} = Runner.resume(adapter, target, id)
    {:ok, %{setup: %{"status" => setup}}} = Runner.current_status(adapter, target, false)
    true = setup in ["ok", "pending"]
    IO.puts("#{provider} setup check #{setup}")
    "0" = sql("SELECT count(*) FROM plugin_installations")
    pending!()
    IO.puts("#{provider} blocked with transport exit 0")

    sql("""
    INSERT INTO plugin_installations VALUES ('retired','installation',gen_random_uuid(),1,true,'active','old',1,'{}','{}','{}',now(),now());
    ALTER TABLE plugin_installations ADD CONSTRAINT block_plugin CHECK (status <> 'removed')
    """)

    second = %{target | revision: "second"}
    {:error, :blocked} = Runner.deploy(adapter, second)
    {:error, :unverified} = Runner.current_status(adapter, second, true)
    %{"postdeploy" => "pending", "generation" => 2, "digest" => digest} = status()
    true = digest != first.digest
    sql("ALTER TABLE plugin_installations DROP CONSTRAINT block_plugin")

    IO.puts("#{provider} rollback")
    rollback = Map.merge(second, %{rollback: id, compatible_digest: first.digest})
    {:ok, %{generation: 3} = restored} = Runner.deploy(adapter, rollback)
    true = Map.take(restored, Config.artifact()) == Map.take(first, Config.artifact())
    "removed" = sql("SELECT status FROM plugin_installations WHERE plugin_id='retired'")
    pending!()

    IO.puts("#{provider} superseded after rollout")
    Process.put(:scenario, {:stale, target})
    {:error, :stale} = Runner.deploy(adapter, second)
    %{"generation" => 5, "postdeploy" => "pending"} = status()
    pending!()
  end

  defp pending! do
    "pending|0|0" =
      sql("""
      SELECT r.status,r.attempts,(SELECT count(*) FROM data_migration_approvals WHERE run_id=r.id)
      FROM data_migration_runs r JOIN data_migration_definitions d ON d.id=r.definition_id
      WHERE d.owner='goodbase.spending'
      """)

    IO.puts("financial approval pending, zero attempts")
  end

  defp sql(query) do
    {out, 0} = System.cmd("psql", ["-XAtq", "-v", "ON_ERROR_STOP=1", "-c", query])
    String.trim(out)
  end

  defp root, do: Path.join(System.tmp_dir!(), "release")

  defp invoke(cmd, args, env, expected) do
    {out, code} =
      System.cmd(Path.join(root(), "bin/" <> cmd), args,
        cd: root(),
        env: env,
        stderr_to_stdout: true
      )

    if code != expected do
      IO.puts("#{cmd} expected exit #{expected}, got #{code}")
      raise "release failed"
    end

    out
  end

  defp json(out), do: out |> String.trim() |> String.split("\n") |> List.last() |> JSON.decode!()
  defp status, do: invoke("data-migrations", ["status"], [], 0) |> json()
  defp plan, do: invoke("data-migrations", ["plan"], [], 0)

  defp protocol_beam_path do
    [file] = Path.wildcard(root() <> "/lib/goodbase-*/ebin/Elixir.GoodBase.Release.Protocol.beam")
    file
  end

  defp recompile_protocol_for_build_id("GOODBASE_BUILD_ID=" <> id) do
    {_, 0} =
      System.cmd(
        "elixirc",
        [
          "--ignore-module-conflict",
          "-pa",
          root() <> "/lib/*/ebin",
          "-o",
          Path.dirname(protocol_beam_path()),
          "../../app/apps/goodbase/lib/goodbase/release/protocol.ex"
        ],
        env: [{"GOODBASE_BUILD_ID", id}]
      )

    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, id), case: :lower)
    Process.put(digest, {id, File.read!(protocol_beam_path())})
    Process.put(:latest, digest)
    digest
  end

  defp restore_protocol_beam(digest) do
    {id, bytes} = Process.get(digest)
    File.write!(protocol_beam_path(), bytes)
    id
  end

  defp ok(data), do: {:ok, 0, JSON.encode!(data)}
  defp arg(args, key), do: Enum.at(args, Enum.find_index(args, &(&1 == key)) + 1)

  defp exec("docker", ["buildx" | _] = args, _) do
    digest = recompile_protocol_for_build_id(arg(args, "--build-arg"))
    File.write!(arg(args, "--metadata-file"), JSON.encode!(%{"containerimage.digest" => digest}))
    {:ok, 0, ""}
  end

  defp exec("ssh", args, _) do
    "goodbase-ssh " <> payload = List.last(args)

    %{"phase" => phase, "release" => r} =
      request = payload |> Base.url_decode64!(padding: false) |> JSON.decode!()

    restore_protocol_beam(r["digest"])

    env =
      for k <- ~w(build_id migration_plan_digest revision),
          into: request["env"] || %{},
          do: {"GOODBASE_DEPLOY_" <> String.upcase(k), r[k]}

    result =
      case phase do
        "prepare" ->
          Map.put(json(plan()), "compatible", request["rollback"])

        "preflight" ->
          if prior = Process.get(:active) do
            restore_protocol_beam(prior["digest"])
            %{"shutdown_ms" => 0} = json(invoke("data-migrations", ["shutdown"], [], 0))
            restore_protocol_beam(r["digest"])
          end

          %{"shutdown_ms" => 0} = json(invoke("data-migrations", ["shutdown"], env, 0))
          true

        "migrate" ->
          invoke("migrate", [], env, 0)
          true

        "rollout" ->
          Process.put(:active, r)
          true

        "await_ready" ->
          r == Process.get(:active)

        "status" ->
          %{
            ready: r == Process.get(:active),
            status: json(invoke("data-migrations", ["status"], env, 0))
          }

        "postdeploy" ->
          {code, out} = post(request["args"], env)
          %{code: code, stdout: out}

        "setup_check" ->
          %{code: 0, stdout: invoke("setup-check", ["--json"], env, 0)}
      end

    ok(%{ok: result})
  end

  defp exec("fly", ["config", "show" | _], _),
    do: ok(%{app: "demo", kill_timeout: 300, deploy: %{release_command: "/app/bin/migrate"}})

  defp exec("fly", ["releases" | _], _), do: ok([])

  defp exec("fly", ["deploy" | _] = args, _) do
    if "--push" in args do
      recompile_protocol_for_build_id(arg(args, "--build-arg"))
    else
      env =
        for ["--env", pair] <- Enum.chunk_every(args, 2, 1, :discard),
            into: %{},
            do: List.to_tuple(String.split(pair, "=", parts: 2))

      invoke("migrate", [], env, 0)

      Process.put(:machine, %{
        id: "a1",
        region: "iad",
        state: "started",
        image_ref: %{
          registry: "registry.fly.io",
          repository: "demo",
          digest: env["GOODBASE_DEPLOY_DIGEST"]
        },
        config: %{image: arg(args, "--image"), metadata: %{fly_process_group: "web"}, env: env},
        checks: [%{name: "ready", status: "passing"}]
      })
    end

    {:ok, 0, ""}
  end

  defp exec("curl", args, _) do
    digest =
      case Path.basename(List.last(args)) do
        "gb-" <> _ -> Process.get(:latest)
        "sha256:" <> _ = d -> d
      end

    body = restore_protocol_beam(digest)
    {:ok, 0, body <> "\n200\n" <> digest}
  end

  defp exec("docker", ["run" | _] = argv, _) do
    case List.last(argv) do
      "plan" -> {:ok, 0, plan()}
      "budget" -> {:ok, 0, invoke("data-migrations", ["budget"], [], 0)}
    end
  end

  defp exec("fly", ["machine", "list" | _], _), do: ok(List.wrap(Process.get(:machine)))

  defp exec("fly", ["machine", "exec", "a1", cmd | _], _) do
    env = Process.get(:machine).config.env

    {code, out} =
      case String.split(cmd) do
        ["/app/bin/data-migrations", "shutdown"] ->
          candidate = File.read!(protocol_beam_path())
          restore_protocol_beam(env["GOODBASE_DEPLOY_DIGEST"])
          observation = invoke("data-migrations", ["shutdown"], env, 0)
          File.write!(protocol_beam_path(), candidate)
          {0, observation}

        ["/app/bin/data-migrations", "status"] ->
          {0, invoke("data-migrations", ["status"], env, 0)}

        ["/app/bin/postdeploy" | args] ->
          post(args, env)

        ["/app/bin/setup-check", "--json"] ->
          {0, invoke("setup-check", ["--json"], env, 0)}
      end

    ok(%{exit_code: code, stdout: out, stderr: ""})
  end

  defp post(args, env) do
    case Process.get(:scenario) do
      :busy ->
        locker =
          Port.open({:spawn_executable, System.find_executable("psql")}, [
            :binary,
            args: ["-XAtq"]
          ])

        try do
          Port.command(
            locker,
            "SELECT pg_try_advisory_lock(hashtext('goodbase.plugins.deploy'));\n"
          )

          receive do
            {^locker, {:data, "t\n"}} -> result(args, env, 75, "busy")
          after
            5000 -> raise "lock failed"
          end
        after
          Port.close(locker)
        end

      {:stale, t} ->
        admit_competing_generation(t)
        restore_protocol_beam(env["GOODBASE_DEPLOY_DIGEST"])
        result(args, env, 1, "stale")

      :normal ->
        if env["GOODBASE_DEPLOY_GENERATION"] == "2",
          do: result(args, env, 1, "blocked"),
          else: result(args, env, 0, "ok")
    end
  end

  # Builds its own image, because the release under test may lack a build ID.
  defp admit_competing_generation(t) do
    latest = Process.get(:latest)
    digest = recompile_protocol_for_build_id("GOODBASE_BUILD_ID=competing")
    Process.put(:latest, latest)
    package = json(plan())

    newer = %{
      environment: t.environment,
      generation: 5,
      deployment_id: "competing",
      digest: digest,
      build_id: package["build_id"],
      plugin_fingerprint: package["plugin_fingerprint"],
      migration_plan_digest: package["migration_plan_digest"]
    }

    IO.puts("competing generation 5 build #{newer.build_id}")
    invoke("migrate", [], Map.merge(Command.env(newer), Evidence.env(t, newer)), 0)
  end

  defp result(args, env, code, expected) do
    out = invoke("postdeploy", args, env, code)
    %{"status" => ^expected, "generation" => g, "failures" => failures} = json(out)
    IO.puts("postdeploy generation #{g} exit #{code} #{expected} #{inspect(failures)}")
    if expected == "blocked", do: ["plugin_blocked"] = failures
    {code, out}
  end
end
