defmodule GoodBase.Observability.ReleaseTest do
  # Release.setup/0 holds a connection while a task runs the migrations, which
  # the SQL sandbox cannot share. These tests commit and drop the schema.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Observability
  alias GoodBase.Observability.Release
  alias GoodBase.{Repo, TestEnv}

  setup do
    Sandbox.mode(Repo, :auto)
    drop = fn -> Repo.query!("DROP SCHEMA IF EXISTS goodbase_observability CASCADE") end
    drop.()

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      drop.()
      Sandbox.mode(Repo, :manual)
    end)

    {id, epoch} = {Ecto.UUID.generate(), Ecto.UUID.generate()}
    TestEnv.put_env_on_exit(:goodbase_observability, Observability, target_id: id, epoch: epoch)
    %{id: id, epoch: epoch}
  end

  test "setup creates the target once and keeps its history", ctx do
    assert Release.setup() == :created
    assert Release.status() == :ready
    {:ok, epoch} = Ecto.UUID.dump(ctx.epoch)

    Repo.query!(
      """
      INSERT INTO goodbase_observability.collectors
        (epoch, collector_id, node_id, boot_id, build_id, rollout_id)
      VALUES ($1, gen_random_uuid(), 'web-1', gen_random_uuid(), 'build-1', 'unknown')
      """,
      [epoch]
    )

    assert Release.setup() == :unchanged
    assert Repo.query!("SELECT count(*) FROM goodbase_observability.collectors").rows == [[1]]
  end

  test "setup refuses another target, a fenced target and a separate database" do
    assert Release.setup() == :created
    other = Ecto.UUID.generate()
    target = Application.fetch_env!(:goodbase_observability, Observability)

    TestEnv.put_env_on_exit(
      :goodbase_observability,
      Observability,
      Keyword.put(target, :epoch, other)
    )

    assert_raise RuntimeError,
                 ~r/belongs to another target.*epoch #{target[:epoch]}/s,
                 &Release.setup/0

    TestEnv.put_env_on_exit(:goodbase_observability, Observability, target)
    Repo.query!("UPDATE goodbase_observability.storage_info SET fenced = true")
    assert_raise RuntimeError, ~r/This target is fenced/, &Release.setup/0

    System.put_env("OBSERVABILITY_STORAGE", "database")
    on_exit(fn -> System.delete_env("OBSERVABILITY_STORAGE") end)
    assert_raise RuntimeError, ~r/Provision one target/, &Release.setup/0
  end

  test "a coordinated host refuses to migrate without its signed proof" do
    System.put_env("GOODBASE_COORDINATED_ENVIRONMENT", "staging")
    on_exit(fn -> System.delete_env("GOODBASE_COORDINATED_ENVIRONMENT") end)

    for run <- [&Release.setup/0, &Release.migrate/0] do
      assert_raise RuntimeError, "current signed host migration required", run
    end

    assert Release.status() == :unprovisioned
    System.delete_env("GOODBASE_COORDINATED_ENVIRONMENT")
    assert Release.setup() == :created
  end

  describe "the host migration" do
    test "leaves storage alone while collection is off" do
      assert :ok = GoodBase.Release.run_post_migrate_tasks()
      assert Release.status() == :unprovisioned
    end

    test "provisions the target once collection is on" do
      enable()
      assert :ok = GoodBase.Release.run_post_migrate_tasks()
      assert Release.status() == :ready
      assert :ok = GoodBase.Release.run_post_migrate_tasks()
      assert Release.setup() == :unchanged
    end

    test "provisions inside the transaction a signed deployment opens" do
      enable()
      assert {:ok, :ok} = Repo.transact(fn -> {:ok, Release.post_migrate()} end)
      assert Release.status() == :ready
    end

    test "stops when the target cannot be made ready" do
      enable()
      assert :ok = Release.post_migrate()
      Repo.query!("UPDATE goodbase_observability.storage_info SET fenced = true")
      assert_raise RuntimeError, ~r/This target is fenced/, &Release.post_migrate/0

      TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled: true)
      assert_raise RuntimeError, ~r/OBSERVABILITY_TARGET_ID/, &Release.post_migrate/0
    end
  end

  defp enable do
    opts = Application.fetch_env!(:goodbase_observability, Observability)
    enabled = Keyword.put(opts, :enabled, true)
    TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled)
  end
end
