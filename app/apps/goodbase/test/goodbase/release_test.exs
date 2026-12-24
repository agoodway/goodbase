defmodule GoodBase.ReleaseTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts
  alias GoodBase.DataMigration.{PluginSource, Store}
  alias GoodBase.Plugins.Deployment
  alias GoodBase.Release
  alias GoodBase.Repo
  alias GoodBase.Settings.Cache
  alias GoodBase.TestEnv

  test "bootstrap links work once with the enabled login method" do
    GoodBase.DataCase.setup_sandbox(%{async: false})

    on_exit(fn ->
      Cache.delete("auth:magic_link_enabled")
      Cache.delete("auth:password_enabled")
    end)

    email = "first@example.com"
    Cache.put("auth:magic_link_enabled", true)
    assert {:ok, message} = Release.create_superadmin(email)
    [_, token] = Regex.run(~r{/users/log-in/(\S+)}, message)

    assert {:ok, {%{superadmin: true, email: ^email}, _}} =
             Accounts.login_user_by_magic_link(token)

    assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)

    Cache.put("auth:magic_link_enabled", false)
    Cache.put("auth:password_enabled", true)
    assert {:ok, message} = Release.create_superadmin(email)
    [_, token] = Regex.run(~r{/users/reset-password/(\S+)}, message)
    assert %{email: ^email} = user = Accounts.get_user_by_reset_password_token(token)

    assert {:ok, _} =
             Accounts.reset_user_password(user, %{
               password: GoodBase.AccountsFixtures.valid_user_password()
             })

    refute Accounts.get_user_by_reset_password_token(token)

    Cache.put("auth:password_enabled", false)
    assert {:ok, message} = Release.create_superadmin(email)
    assert message =~ "Email login is disabled"
    refute message =~ "/users/"
  end

  defmodule FakeTasks do
    def ok_task(pid) do
      send(pid, :ok_task)
      :ok
    end

    def ok_tuple_task(pid, tag) do
      send(pid, {:ok_tuple_task, tag})
      {:ok, tag}
    end

    def failing_task do
      {:error, :db_unavailable}
    end
  end

  test "standalone rollback with an excluded core repo never queries the ledger" do
    TestEnv.put_env_on_exit(:goodbase, Release, exclude_repos: [Repo])
    assert :ran = Deployment.rollback!(%{chains: %{}, fingerprint: "empty"}, fn -> :ran end)
  end

  test "status reports a standalone database without inventing receipts" do
    GoodBase.DataCase.setup_sandbox(%{async: false})
    assert %{status: :uncoordinated} == Release.Ledger.status()
  end

  test "status distinguishes an unstarted postdeploy from a lost in-flight response" do
    GoodBase.DataCase.setup_sandbox(%{async: false})
    hash = String.duplicate("b", 64)

    {:ok, row} =
      Store.begin_deploy(%{
        environment: "staging",
        generation: 1,
        deployment_id: "demo",
        build_id: "build",
        digest: "sha256:" <> hash,
        plugin_fingerprint: hash,
        plan_digest: hash
      })

    Release.Ledger.once!(row, "migrate", fn -> 0 end)
    assert %{postdeploy_started: false} = Release.Ledger.status()
    Release.Ledger.once!(row, "postdeploy_started", fn -> 0 end)
    assert %{postdeploy_started: true, postdeploy: "pending"} = Release.Ledger.status()
  end

  test "Ledger.standalone!/0, admit!/1 cross-env mismatch, rollback/2, postdeploy/1, and data_migrations!/0 guardrails" do
    GoodBase.DataCase.setup_sandbox(%{async: false})
    plan = Deployment.plan!()
    digest = PluginSource.build!(Deployment.catalog!()).digest

    intent = %{
      environment: "staging",
      generation: 1,
      deployment_id: "deploy-1",
      build_id: "build-1",
      digest: "sha256:" <> digest,
      plugin_fingerprint: plan.fingerprint,
      plan_digest: digest
    }

    assert :ok = Release.Ledger.standalone!()
    row = Release.Ledger.admit!(intent)
    assert row.environment == "staging"

    assert_raise RuntimeError, ~r/coordinated deployment required/, fn ->
      Release.Ledger.standalone!()
    end

    assert_raise RuntimeError, ~r/deployment environment mismatch/, fn ->
      Release.Ledger.admit!(%{intent | environment: "production", generation: 2})
    end

    saved_env = System.get_env("GOODBASE_COORDINATED_ENVIRONMENT")
    System.put_env("GOODBASE_COORDINATED_ENVIRONMENT", "staging")

    try do
      assert_raise RuntimeError, ~r/coordinated deployment required/, fn ->
        Release.rollback(Repo, 0)
      end
    after
      if saved_env,
        do: System.put_env("GOODBASE_COORDINATED_ENVIRONMENT", saved_env),
        else: System.delete_env("GOODBASE_COORDINATED_ENVIRONMENT")
    end

    assert {:error, %{status: :blocked, failures: ["invalid_intent"]}} =
             Release.postdeploy(%{environment: "staging"})

    saved_argv = System.argv()
    System.argv(["retry"])

    try do
      assert_raise ArgumentError, ~r/expected plan or status/, fn ->
        Release.data_migrations!()
      end
    after
      System.argv(saved_argv)
    end
  end

  test "Deployment.serialize!/2 enforces advisory lock contention even with empty chains" do
    opts =
      Keyword.take(Repo.config(), [
        :hostname,
        :port,
        :username,
        :password,
        :database,
        :socket_dir,
        :ssl
      ])

    {:ok, conn} = Postgrex.start_link(opts)

    try do
      %{rows: [[true]]} =
        Postgrex.query!(
          conn,
          "SELECT pg_try_advisory_lock(hashtext('goodbase.plugins.deploy'))",
          []
        )

      Sandbox.unboxed_run(Repo, fn ->
        assert_raise RuntimeError, "another plugin deployment is running", fn ->
          Deployment.serialize!(%{chains: %{}, fingerprint: "empty"}, fn -> :ok end)
        end
      end)
    after
      GenServer.stop(conn)
    end
  end

  test "plugin preflight requires a contiguous ledger and exact tracking before and after migration" do
    GoodBase.DataCase.setup_sandbox(%{async: false})
    schema = %{label: "LedgerTest", prefix: "test_plugin_ledger", target: 2}
    chain = %{plugin: %{schema: schema}, versions: [91, 92]}
    plan = %{chains: %{"example.ledger" => chain}}
    assert :ok = Deployment.verify_repo!(Repo, plan, :preflight)
    assert_raise ArgumentError, fn -> Deployment.verify_repo!(Repo, plan, :final) end
    Repo.query!("INSERT INTO schema_migrations(version) VALUES (92)")
    assert_raise ArgumentError, fn -> Deployment.verify_repo!(Repo, plan, :preflight) end
    Repo.query!("INSERT INTO schema_migrations(version) VALUES (91)")
    Repo.query!("CREATE SCHEMA test_plugin_ledger")
    assert_raise RuntimeError, fn -> Deployment.verify_repo!(Repo, plan, :preflight) end
    Repo.query!("CREATE TABLE test_plugin_ledger.schema_version(id int)")

    Repo.query!(
      "COMMENT ON TABLE test_plugin_ledger.schema_version IS 'LedgerTest version=2 garbage'"
    )

    assert_raise RuntimeError, fn -> Deployment.verify_repo!(Repo, plan, :final) end
    Repo.query!("COMMENT ON TABLE test_plugin_ledger.schema_version IS 'LedgerTest version=2'")
    assert :ok = Deployment.verify_repo!(Repo, plan, :final)
  end

  @tag :tmp_dir
  test "an irreversible version stops the entire rollback range", %{tmp_dir: dir} do
    GoodBase.DataCase.setup_sandbox(%{async: false})
    Repo.query!("INSERT INTO schema_migrations(version) VALUES (91),(92)")
    File.write!(Path.join(dir, "90_earlier.exs"), "raise \"earlier down ran\"")
    Repo.query!("INSERT INTO schema_migrations(version) VALUES (90)")
    File.write!(Path.join(dir, "92_later.exs"), "raise \"later down ran\"")
    TestEnv.put_env_on_exit(:goodbase, Release, irreversible_migrations: [91])

    for opts <- [[to: 91], [to_exclusive: 90], [step: 2], [all: true]] do
      assert_raise RuntimeError, ~r/irreversible migration/, fn ->
        Release.rollback_range!(Repo, [dir], :down, opts)
      end
    end

    File.write!(Path.join(dir, "91_barrier.exs"), "")

    assert_raise RuntimeError, ~r/irreversible migration/, fn ->
      Release.rollback_range!(Repo, [dir], :down, to: 91)
    end
  end

  test "GoodBase apps use unique migration versions across the shared repo" do
    migrations =
      Path.expand("../../../goodbase*/priv/repo/migrations/[0-9]*_*.exs", __DIR__)
      |> Path.wildcard()

    assert migrations != []

    duplicates =
      migrations
      |> Enum.group_by(&(Integer.parse(Path.basename(&1)) |> elem(0)))
      |> Enum.filter(fn {_, paths} -> length(paths) > 1 end)

    assert duplicates == []
  end

  test "migration_paths/1 lists goodbase's migrations first and skips apps without any" do
    goodbase = Path.join(:code.priv_dir(:goodbase), "repo/migrations")
    paths = Release.migration_paths(GoodBase.Repo)
    assert hd(paths) == goodbase

    TestEnv.put_env_on_exit(:phoenix_pubsub, :ecto_repos, [GoodBase.Repo])

    assert Release.migration_paths(GoodBase.Repo) == paths
  end

  test "migration_paths/1 is empty for a repo no app migrates" do
    assert Release.migration_paths(NotARepo) == []
  end

  test "migration_paths/1 derives per-repo migration paths for secondary repos and custom :priv" do
    unique = System.unique_integer([:positive])
    app_name = :"fake_release_app_#{unique}"
    tmp_root = Path.join(System.tmp_dir!(), "goodbase_release_app_#{unique}")
    app_dir = Path.join(tmp_root, Atom.to_string(app_name))
    ebin_dir = Path.join(app_dir, "ebin")
    primary_migrations = Path.join(app_dir, "priv/repo/migrations")
    analytics_migrations = Path.join(app_dir, "priv/analytics_repo/migrations")
    custom_migrations = Path.join(app_dir, "priv/custom_store/migrations")

    Enum.each(
      [ebin_dir, primary_migrations, analytics_migrations, custom_migrations],
      &File.mkdir_p!/1
    )

    app_spec = """
    {application, '#{app_name}', [
      {description, "fake release app"},
      {vsn, "0.1.0"},
      {modules, []},
      {registered, []},
      {applications, [kernel, stdlib]},
      {env, [
        {ecto_repos, ['Elixir.GoodBase.Repo', 'Elixir.FakeRelease.AnalyticsRepo', 'Elixir.FakeRelease.CustomRepo']}
      ]}
    ]}.
    """

    File.write!(Path.join(ebin_dir, "#{app_name}.app"), app_spec)

    ebin_charlist = String.to_charlist(ebin_dir)
    true = :code.add_patha(ebin_charlist)
    :ok = Application.load(app_name)
    TestEnv.put_env_on_exit(app_name, FakeRelease.CustomRepo, priv: "priv/custom_store")

    on_exit(fn ->
      _ = Application.unload(app_name)
      _ = :code.del_path(ebin_charlist)
      File.rm_rf!(tmp_root)
    end)

    assert primary_migrations in Release.migration_paths(GoodBase.Repo)
    assert Release.migration_paths(FakeRelease.AnalyticsRepo) == [analytics_migrations]
    assert Release.migration_paths(FakeRelease.CustomRepo) == [custom_migrations]
  end

  describe "repos/0" do
    test "discovers repos across loaded apps with GoodBase.Repo first and honors exclude_repos" do
      TestEnv.put_env_on_exit(:goodbase, Release, [])
      baseline = Release.repos()
      assert hd(baseline) == GoodBase.Repo

      TestEnv.put_env_on_exit(:phoenix_pubsub, :ecto_repos, [
        Zebra.Repo,
        GoodBase.Repo,
        Alpha.Repo
      ])

      expected_rest =
        (baseline ++ [Alpha.Repo, Zebra.Repo])
        |> Enum.reject(&(&1 == GoodBase.Repo))
        |> Enum.uniq()
        |> Enum.sort()

      assert Release.repos() == [GoodBase.Repo | expected_rest]

      TestEnv.put_env_on_exit(:goodbase, Release, exclude_repos: [Zebra.Repo])
      assert Release.repos() == [GoodBase.Repo | List.delete(expected_rest, Zebra.Repo)]
    end
  end

  describe "post_migrate_tasks/0 and run_post_migrate_tasks/0" do
    test "merges :extra_release_tasks and GoodBase.Release :post_migrate in order and deduplicates" do
      TestEnv.put_env_on_exit(:goodbase, :extra_release_tasks,
        first: {ModA, :run},
        disabled: false,
        multi: [{ModB, :run, [:arg1]}, {ModA, :run}]
      )

      TestEnv.put_env_on_exit(:goodbase, Release,
        post_migrate: [{ModB, :run, [:arg1]}, {ModC, :seed}]
      )

      assert Release.post_migrate_tasks() == [
               {ModA, :run, []},
               {ModB, :run, [:arg1]},
               {ModC, :seed, []}
             ]
    end

    test "raises ArgumentError on malformed post-migrate task entries" do
      TestEnv.put_env_on_exit(:goodbase, Release, post_migrate: [:not_a_tuple])

      assert_raise ArgumentError, ~r/expected release task/, fn ->
        Release.post_migrate_tasks()
      end
    end

    test "run_post_migrate_tasks/0 executes tasks accepting :ok and {:ok, _}" do
      parent = self()

      TestEnv.put_env_on_exit(:goodbase, :extra_release_tasks,
        one: {FakeTasks, :ok_task, [parent]}
      )

      TestEnv.put_env_on_exit(:goodbase, Release,
        post_migrate: [{FakeTasks, :ok_tuple_task, [parent, :done]}]
      )

      assert :ok = Release.run_post_migrate_tasks()
      assert_received :ok_task
      assert_received {:ok_tuple_task, :done}
    end

    test "run_post_migrate_tasks/0 raises loudly when a task fails" do
      TestEnv.put_env_on_exit(:goodbase, :extra_release_tasks, [])
      TestEnv.put_env_on_exit(:goodbase, Release, post_migrate: [{FakeTasks, :failing_task}])

      assert_raise RuntimeError, ~r/Release post-migrate task.*failed.*:db_unavailable/, fn ->
        Release.run_post_migrate_tasks()
      end
    end
  end
end
