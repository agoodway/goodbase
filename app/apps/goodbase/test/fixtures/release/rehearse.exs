Code.require_file("intent.exs", __DIR__)

defmodule Rehearse do
  import FixtureIntent

  def run(path) do
    db = "gb_release_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    System.put_env(%{
      "PGHOST" => "127.0.0.1",
      "PGPORT" => "5432",
      "PGUSER" => "postgres",
      "PGPASSWORD" => "postgres"
    })

    {_, 0} = System.cmd("createdb", [db])
    tmp = Path.join(System.tmp_dir!(), db)

    try do
      File.cp_r!(path, tmp)
      File.cd!(tmp, fn -> check(db) end)
    after
      File.rm_rf!(tmp)
      {_, 0} = System.cmd("dropdb", [db])
    end
  end

  defp check(db) do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    plan = invoke("data-migrations", ["plan"], [], 0) |> json()
    "build-42" = plan["build_id"]
    invoke("data-migrations", ["retry", "--actor", "1"], [], 1)

    runtime = [
      {"DATABASE_URL", "ecto://postgres:postgres@127.0.0.1/#{db}"},
      {"MAILER_ADAPTER", "disabled"},
      {"TANGO_ENCRYPTION_KEY", Base.encode64(:crypto.strong_rand_bytes(32))},
      {"SECRET_KEY_BASE", Base.encode64(:crypto.strong_rand_bytes(64))},
      {"GA_API_KEY_SECRET", "synthetic"},
      {"GOODBASE_DEPLOY_PUBLIC_KEY", Base.encode64(pub)}
    ]

    standalone = db <> "_standalone"
    {_, 0} = System.cmd("createdb", [standalone])

    try do
      local =
        List.keyreplace(
          runtime,
          "DATABASE_URL",
          0,
          {"DATABASE_URL", "ecto://postgres:postgres@127.0.0.1/#{standalone}"}
        )

      invoke("migrate", [], local, 0)
      invoke("goodbase", ["eval", "GoodBase.Release.sync_plugins!()"], local, 0)
      "0" = sql(standalone, "SELECT count(*) FROM data_migration_deployments")
    after
      {_, 0} = System.cmd("dropdb", [standalone])
    end

    env = [{"GOODBASE_COORDINATED_ENVIRONMENT", "staging"} | runtime]
    invoke("migrate", [], env, 1)
    invoke("migrate", [], [{"GOODBASE_DEPLOY_GENERATION", "1"} | runtime], 1)
    {migration, post} = signed(42, plan, priv)

    invoke(
      "migrate",
      [],
      migration ++ env ++ [{"GOODBASE_DEPLOY_MIGRATION_PLAN_DIGEST", String.duplicate("0", 64)}],
      1
    )

    "t" = sql(db, "SELECT to_regclass('schema_migrations') IS NULL")
    [config] = Path.wildcard("releases/*/runtime.exs")

    File.write!(
      config,
      """

      config :goodbase, :extra_release_tasks,
        first: {GoodBase.Repo, :query, ["INSERT INTO hook_calls VALUES (1)"]},
        second: {GoodBase.Repo, :query, ["SELECT * FROM hook_ready"]}
      """,
      [:append]
    )

    sql(db, "CREATE TABLE hook_calls (id integer PRIMARY KEY)")
    invoke("migrate", [], migration ++ env, 1)
    %{"migrate" => "pending", "generation" => 42} = status(env)
    "1" = sql(db, "SELECT count(*) FROM hook_calls")
    invoke("postdeploy", post, env, 1)

    sql(
      db,
      "CREATE TABLE hook_ready (id integer); ALTER TABLE hook_calls DROP CONSTRAINT hook_calls_pkey"
    )

    invoke("migrate", [], migration ++ env, 0)
    invoke("migrate", [], migration ++ env, 0)
    "1" = sql(db, "SELECT count(*) FROM hook_calls")
    invoke("postdeploy", List.replace_at(post, -1, elem(hd(migration), 1)), env, 1)
    invoke("postdeploy", List.replace_at(post, 7, "sha256:" <> String.duplicate("b", 64)), env, 1)
    invoke("migrate", [], runtime, 1)
    invoke("goodbase", ["eval", "GoodBase.Release.sync_plugins!()"], runtime, 1)
    {changed, _} = signed(42, plan, priv, "b")
    invoke("migrate", [], changed ++ env, 1)
    %{"migrate" => "ok", "postdeploy" => "pending"} = status(env)

    sql(db, """
    INSERT INTO plugin_installations VALUES ('retired','installation',gen_random_uuid(),1,true,'active','old',1,'{}','{}','{}',now(),now())
    """)

    locker =
      Port.open({:spawn_executable, System.find_executable("psql")}, [
        :binary,
        args: ["-XAtq", db]
      ])

    Port.command(locker, "SELECT pg_try_advisory_lock(hashtext('goodbase.plugins.deploy'));\n")

    receive do
      {^locker, {:data, "t\n"}} -> :ok
    after
      5000 -> raise "lock failed"
    end

    %{"status" => "busy"} = invoke("postdeploy", post, env, 75) |> json()
    Port.close(locker)
    %{"status" => "ok"} = result = invoke("postdeploy", post, env, 0) |> json()
    ^result = invoke("postdeploy", post, env, 0) |> json()
    "removed" = sql(db, "SELECT status FROM plugin_installations WHERE plugin_id='retired'")
    %{"postdeploy" => "ok", "generation" => 42} = current = status(env)
    ^plan = Map.take(current, Map.keys(plan))
    original = File.read!(config)
    File.write!(config, "
config :goodbase, :extra_data_migrations, plugin_sync: false
", [:append])
    empty = invoke("data-migrations", ["plan"], [], 0) |> json()
    {next, empty_args} = signed(43, empty, priv, "b")
    invoke("migrate", [], next ++ env, 0)
    %{"status" => "ok", "completed" => 0} = invoke("postdeploy", empty_args, env, 0) |> json()
    File.write!(config, original)
    {rollback, args} = signed(44, plan, priv)
    invoke("migrate", [], rollback ++ env, 0)
    invoke("migrate", [], migration ++ env, 1)
    %{"status" => "stale"} = invoke("postdeploy", post, env, 1) |> json()

    sql(
      db,
      "UPDATE plugin_installations SET status='active'; ALTER TABLE plugin_installations ADD CONSTRAINT block_plugin CHECK (status <> 'removed')"
    )

    %{"status" => "blocked", "failures" => ["plugin_blocked"]} =
      invoke("postdeploy", args, env, 1) |> json()

    %{"postdeploy" => "pending"} = status(env)
    IO.puts("Packaged release checks passed")
  end

  defp status(env), do: invoke("data-migrations", ["status"], env, 0) |> json()
  defp json(out), do: out |> String.trim() |> String.split("\n") |> List.last() |> JSON.decode!()

  defp invoke(command, args, env, expected) do
    {out, code} =
      System.cmd(Path.expand("bin/" <> command), args, env: env, stderr_to_stdout: true)

    if code != expected,
      do: raise("#{command} expected #{expected} got #{code}\n#{String.slice(out, -2000, 2000)}")

    out
  end

  defp sql(db, query) do
    {result, 0} = System.cmd("psql", ["-XAtq", db, "-c", query])
    String.trim(result)
  end
end

Rehearse.run(hd(System.argv()))
