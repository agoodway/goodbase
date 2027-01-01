defmodule GoodBase.Observability.StorageTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GoodBase.Observability
  alias GoodBase.Observability.{Collector, MetricsDatabase, Release, Repo, Storage}
  alias GoodBase.TestEnv

  @url "postgres://example/db"

  # {row, :storage in app env (:unset leaves the key out), OBSERVABILITY_STORAGE,
  #  OBSERVABILITY_DATABASE_URL, accepted mode or the setting the error names}
  @agreement [
    {":shared", :shared, nil, nil, {:ok, :shared}},
    {~s("shared"), "shared", nil, nil, {:ok, :shared}},
    {~s("pool"), "pool", nil, nil, {:ok, :pool}},
    {~s("database"), "database", nil, @url, {:ok, :database}},
    {"env only", :unset, "pool", nil, {:ok, :pool}},
    {"env only, database", :unset, "database", @url, {:ok, :database}},
    {"app env wins over env", :shared, "garbage", nil, {:ok, :shared}},
    {"nil", nil, nil, nil, {:ok, :shared}},
    {"unset", :unset, nil, nil, {:ok, :shared}},
    {"garbage atom", :garbage, nil, nil, {:error, :storage}},
    {"garbage string", "Pool", nil, nil, {:error, :storage}},
    {"garbage env", :unset, "garbage", nil, {:error, :storage}},
    {"empty env", :unset, "", nil, {:error, :storage}},
    {"garbage with a URL", "garbage", nil, @url, {:error, :storage}},
    {"URL with shared", :shared, nil, @url, {:error, :url}},
    {"URL with pool", "pool", nil, @url, {:error, :url}},
    {"database without URL", :database, nil, nil, {:error, :url}}
  ]

  setup do
    for name <- ["OBSERVABILITY_DATABASE_URL", "OBSERVABILITY_STORAGE"] do
      old = System.get_env(name)
      System.delete_env(name)
      on_exit(fn -> if old, do: System.put_env(name, old), else: System.delete_env(name) end)
    end

    TestEnv.put_env_on_exit(:goodbase_observability, Repo, [])
    :ok
  end

  test "every consumer reads the storage setting the same way" do
    for {row, storage, env, url, expected} <- @agreement do
      settings = [target_id: Ecto.UUID.generate(), epoch: Ecto.UUID.generate()]
      settings = if storage == :unset, do: settings, else: [{:storage, storage} | settings]
      TestEnv.put_env_on_exit(:goodbase_observability, Observability, settings)
      if env, do: System.put_env("OBSERVABILITY_STORAGE", env)
      if url, do: System.put_env("OBSERVABILITY_DATABASE_URL", url)

      mode = with {:ok, mode} <- expected, do: mode, else: (_ -> nil)

      answers = %{
        config: config_answer(),
        release: release_answer(),
        resolve: resolve_answer(),
        repo: repo_answer()
      }

      # Resolve only says whether storage is usable; the shared mode never starts Repo.
      assert answers == %{
               config: expected,
               release: expected,
               resolve: mode,
               repo: if(mode in [:pool, :database], do: mode)
             },
             "row #{row}: #{inspect(answers)}"

      System.delete_env("OBSERVABILITY_STORAGE")
      System.delete_env("OBSERVABILITY_DATABASE_URL")
    end
  end

  test "a bad storage value is reported as :storage, before the URL or pool size" do
    TestEnv.put_env_on_exit(:goodbase_observability, Observability,
      storage: "garbage",
      target_id: Ecto.UUID.generate(),
      epoch: Ecto.UUID.generate()
    )

    TestEnv.put_env_on_exit(:goodbase_observability, Repo, url: "not a url", pool_size: 0)

    assert {:error, %{setting: :storage, mode: nil, message: message}} = Storage.config()
    assert message =~ ":storage"
    assert message =~ ~s(not "garbage")
    refute message =~ ~r/url|pool_size/i
    assert Release.explain(:invalid_configuration) == message
    assert Release.status() == :invalid_configuration
    refute Release.separate_database?()
  end

  test "schema drift in the accounting triggers or the capacity row is incompatible" do
    MetricsDatabase.start!()
    {:ok, target} = Storage.resolve()
    assert Storage.status(target) == :ready

    for drift <- [
          "ALTER TABLE goodbase_observability.receipts DISABLE TRIGGER release_live_bytes",
          "DELETE FROM goodbase_observability.capacity"
        ] do
      assert {:error, :rolled_back} =
               Repo.transact(fn ->
                 Repo.query!(drift)
                 assert Storage.status(target) == :incompatible_schema, drift
                 {:error, :rolled_back}
               end)

      assert Storage.status(target) == :ready
    end
  end

  test "a missing or conflicting destination cannot fall back to shared storage" do
    configure(:database)
    assert Release.status() == :invalid_configuration
    start_supervised!({Observability, %{}})
    refute Process.whereis(Repo)
    refute Process.whereis(Collector)
    refute Storage.repo()

    TestEnv.put_env_on_exit(:goodbase_observability, Repo,
      url: "postgres://example/db?pool_size=1"
    )

    assert Release.status() == :invalid_configuration
    configure(:shared)
    assert Release.status() == :invalid_configuration
    configure(:pool)
    assert Release.status() == :invalid_configuration
  end

  test "database URLs cannot override explicit TLS settings in either direction" do
    configure(:database)

    for {query, ssl} <- [{false, true}, {false, [verify: :verify_peer]}, {true, false}] do
      TestEnv.put_env_on_exit(:goodbase_observability, Repo,
        url: "postgres://example/db?ssl=#{query}",
        ssl: ssl
      )

      assert Storage.resolve() == {:error, :invalid_configuration}
    end
  end

  test "matching URL TLS preserves client options without logging the key password" do
    configure(:database)
    marker = "synthetic-client-key-password"
    ssl = [verify: :verify_peer, password: marker]

    TestEnv.put_env_on_exit(:goodbase_observability, Repo,
      url: "postgres://example/db?ssl=true",
      ssl: ssl
    )

    log =
      capture_log(fn ->
        assert Repo.config()[:ssl] == ssl
        opts = Repo.runtime_options(:database)

        assert {:ok, config} =
                 Ecto.Repo.Supervisor.init_config(
                   :supervisor,
                   Repo,
                   :goodbase_observability,
                   opts
                 )

        assert config[:ssl] == ssl
      end)

    refute log =~ marker
  end

  test "database URLs can set TLS without an explicit option" do
    configure(:database)

    for enabled <- [true, false] do
      TestEnv.put_env_on_exit(:goodbase_observability, Repo,
        url: "postgres://example/db?ssl=#{enabled}"
      )

      assert Repo.config()[:ssl] == enabled
    end
  end

  test "an unverified pool reaches the primary independently without attaching the collector" do
    configure(:pool)
    primary = Process.whereis(GoodBase.Repo)
    start_supervised!({Observability, %{}})
    assert Process.whereis(Repo) != primary
    assert Repo.query!("SELECT current_database()").rows == [[GoodBase.Repo.config()[:database]]]
    refute Storage.repo()
    refute Process.whereis(Collector)
    stop_supervised!(Observability)
    refute Process.whereis(Repo)
    assert Process.alive?(primary)
  end

  test "a pool restart uses the boot connection even if configuration has changed" do
    configure(:pool)
    opts = Repo.runtime_options(:pool)
    configure(:database)
    TestEnv.put_env_on_exit(:goodbase_observability, Repo, url: "postgres://example/other")
    start_supervised!({Repo, opts})
    assert Repo.query!("SELECT current_database()").rows == [[GoodBase.Repo.config()[:database]]]
  end

  defp config_answer do
    case Storage.config() do
      {:ok, %{mode: mode}} -> {:ok, mode}
      {:error, %{setting: setting}} -> {:error, setting}
    end
  end

  defp release_answer do
    case {Release.mode(), Release.configuration_problem()} do
      {nil, ":storage " <> _} ->
        {:error, :storage}

      {nil, "OBSERVABILITY_DATABASE_URL" <> _} ->
        {:error, :url}

      {nil, "OBSERVABILITY_STORAGE=database requires OBSERVABILITY_DATABASE_URL" <> _} ->
        {:error, :url}

      {nil, message} ->
        {:error, message}

      {mode, _} ->
        {:ok, mode}
    end
  end

  defp resolve_answer do
    case Storage.resolve() do
      {:ok, %{mode: mode}} -> mode
      {:error, :invalid_configuration} -> nil
    end
  end

  defp repo_answer do
    accepted =
      for mode <- [:pool, :database],
          match?([pinned: _, pool_size: _], repo_options(mode)),
          do: mode

    case accepted do
      [] -> nil
      [mode] -> mode
    end
  end

  defp repo_options(mode) do
    Repo.runtime_options(mode)
  rescue
    ArgumentError -> :refused
  end

  defp configure(mode) do
    TestEnv.put_env_on_exit(:goodbase_observability, Observability,
      enabled: true,
      storage: mode,
      target_id: Ecto.UUID.generate(),
      epoch: Ecto.UUID.generate()
    )
  end
end
