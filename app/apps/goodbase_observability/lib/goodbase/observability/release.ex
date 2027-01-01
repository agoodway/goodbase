defmodule GoodBase.Observability.Release do
  @moduledoc "Explicit observability deployment steps. Never runs from application startup."
  alias Ecto.Migrator
  alias GoodBase.DataMigration.Store
  alias GoodBase.Observability
  alias GoodBase.Observability.{Repo, Storage}
  alias GoodBase.Plugins.Deployment
  alias GoodBase.Release.{Ledger, Protocol}

  @schema "goodbase_observability"
  @readme "apps/goodbase_observability/README.md"
  @settings "config :goodbase_observability, GoodBase.Observability"

  @doc "Reports the selected target's state without creating a migration ledger."
  @spec status() :: atom()
  def status do
    with {:ok, target} <- Storage.resolve() do
      with_repo(target.repo, fn -> Storage.status(target) end)
    else
      {:error, reason} -> reason
    end
  rescue
    _ -> :unavailable
  end

  @doc "Fails deployment unless the target is current and unfenced."
  @spec verify() :: :ok
  def verify, do: require_ready!(status())

  @doc "Applies only the packaged observability migrations under the host deployment lock."
  @spec migrate() :: :ok
  def migrate do
    deploy(false)
    :ok
  end

  @doc """
  Provisions a target in the database the app already uses: creates the pinned
  schema when it is absent, then migrates and verifies it under the host
  deployment lock. Returns `:created`, `:migrated` or `:unchanged`. An existing
  target keeps its identity and history. A separate database is refused.
  """
  @spec setup() :: :created | :migrated | :unchanged
  def setup do
    if separate_database?(), do: raise(explain(:separate_database)), else: deploy(true)
  end

  @doc """
  While collection is enabled, provisions a target in the app's own database or
  migrates one that exists. Runs as a post-migrate task of
  `GoodBase.Release.migrate/0`, which already holds the deployment lock and has
  checked any signed intent. Raises when the target cannot be made ready, which
  stops the deployment before rollout.
  """
  @spec post_migrate() :: :ok
  def post_migrate do
    load_apps()
    opts = Application.get_env(:goodbase_observability, Observability, [])
    if opts[:enabled] == true, do: on_own_connection(target!())
    :ok
  end

  # A signed deployment calls the task inside a transaction. The migrator uses a
  # second connection, which cannot see a schema that transaction creates.
  defp on_own_connection(target) do
    task =
      Task.async(fn ->
        try do
          {:ok, prepare(target, target.mode != :database)}
        rescue
          error -> {:error, error, __STACKTRACE__}
        end
      end)

    case Task.await(task, :infinity) do
      {:ok, result} -> result
      {:error, error, stack} -> reraise error, stack
    end
  end

  @doc "The storage mode of a valid configuration (`Storage.config/0`), or nil."
  @spec mode() :: :shared | :pool | :database | nil
  def mode do
    case Storage.config() do
      {:ok, %{mode: mode}} -> mode
      {:error, _} -> nil
    end
  end

  @doc "Whether storage selects a separate database, even one whose settings are invalid."
  @spec separate_database?() :: boolean()
  def separate_database? do
    case Storage.config() do
      {:ok, %{mode: mode}} -> mode == :database
      {:error, %{mode: mode}} -> mode == :database
    end
  end

  @doc """
  Explains a storage status in terms of the setting or file that fixes it.
  Given a running `repo`, a wrong target also names the IDs its schema holds.
  """
  @spec explain(atom(), module() | nil) :: String.t()
  def explain(status, repo \\ nil)

  def explain(:wrong_target, repo) when not is_nil(repo),
    do: explain(:wrong_target) <> found_pin(repo)

  def explain(:ready, _), do: "Observability storage is ready."
  def explain(:invalid_configuration, _), do: configuration_problem()

  def explain(:unprovisioned, _) do
    """
    The database has no #{@schema} schema yet. For a database shared with the app, \
    run `mix goodbase.observability.setup` in development. In a release, \
    `bin/migrate` creates it while collection is enabled, or run \
    `bin/goodbase eval 'GoodBase.Observability.Release.setup()'`. \
    For a separate database, follow "Provision one target" in #{@readme}.\
    """
  end

  def explain(:separate_database, _) do
    "OBSERVABILITY_STORAGE=database uses a separate database, which setup does not " <>
      "provision. Follow \"Provision one target\" in #{@readme}."
  end

  def explain(:pending, _) do
    "The #{@schema} schema needs its migrations. Run `mix goodbase.observability migrate` " <>
      "or `bin/goodbase eval 'GoodBase.Observability.Release.migrate()'`."
  end

  def explain(:wrong_target, _) do
    """
    The #{@schema} schema in this database belongs to another target. Nothing was \
    changed. Either DATABASE_URL points at the wrong database (or \
    OBSERVABILITY_DATABASE_URL at the app's own), or target_id and epoch in \
    #{@settings} (or OBSERVABILITY_TARGET_ID and OBSERVABILITY_EPOCH) name the \
    wrong target.\
    """
  end

  def explain(:fenced, _) do
    """
    This target is fenced: it was moved or removed, so nothing may write to it. \
    Nothing was changed. Never clear a fence. To resume it, follow the rollback \
    procedure in apps/goodbase_observability/CUTOVER.md. In development, if you \
    don't need its history, run `DROP SCHEMA #{@schema} CASCADE;` in the app's \
    database and set up again.\
    """
  end

  def explain(:incompatible_schema, _) do
    """
    The #{@schema} schema has tables, migrations or constraints this release \
    doesn't recognize. Nothing was changed. Compare #{@schema}.schema_migrations \
    with apps/goodbase_observability/priv/observability/migrations and see \
    "Diagnose missing minutes" in #{@readme}.\
    """
  end

  def explain(:unavailable, _) do
    """
    Can't reach the observability database. Check that PostgreSQL is running, \
    that the database exists (`mix ecto.create`) and that DATABASE_URL or \
    config :goodbase, GoodBase.Repo names it. A separate database uses \
    OBSERVABILITY_DATABASE_URL.\
    """
  end

  def explain(status, _), do: "Observability storage reported #{inspect(status)}."

  @doc "Names the setting that makes the target configuration invalid."
  @spec configuration_problem() :: String.t()
  def configuration_problem do
    opts = Application.get_env(:goodbase_observability, Observability, [])

    case Storage.config() do
      {:error, %{message: message}} ->
        message

      {:ok, _} ->
        id_problem(opts[:target_id], "OBSERVABILITY_TARGET_ID", :target_id) ||
          id_problem(opts[:epoch], "OBSERVABILITY_EPOCH", :epoch) ||
          "Observability storage configuration is valid."
    end
  end

  defp id_problem(nil, variable, key) do
    case System.get_env(variable) do
      nil ->
        "Set #{key} in #{@settings}, or #{variable}. In development " <>
          "`mix goodbase.observability.setup` writes both IDs; for a release, generate " <>
          "each UUID once with `uuidgen` and keep it."

      value ->
        if uuid?(value), do: nil, else: "#{variable} must be a UUID."
    end
  end

  defp id_problem(value, _, key), do: if(uuid?(value), do: nil, else: "#{key} must be a UUID.")

  defp uuid?(value),
    do: is_binary(value) and byte_size(value) == 36 and match?({:ok, _}, Ecto.UUID.cast(value))

  defp deploy(provision?) do
    load_apps()
    target = target!()

    unless GoodBase.Repo in GoodBase.Release.repos(),
      do: raise("primary deployment lock unavailable")

    plan = Deployment.plan!()

    Deployment.serialize!(plan, fn ->
      authorize!(plan)
      prepare(target, provision?)
    end)
  end

  defp load_apps do
    Application.ensure_all_started(:ssl)
    for app <- Application.fetch_env!(:goodbase, :active_apps), do: Application.ensure_loaded(app)
  end

  defp target! do
    case Storage.resolve() do
      {:ok, target} -> target
      {:error, _} -> raise configuration_problem()
    end
  end

  defp prepare(target, provision?) do
    repo = if target.mode == :database, do: Repo, else: GoodBase.Repo
    with_repo(repo, fn -> migrate_target(%{target | repo: repo}, provision?) end)
  end

  defp authorize!(plan) do
    if Protocol.standalone?(), do: Ledger.standalone!(), else: require_receipt!(plan)
  end

  defp require_receipt!(plan) do
    with {:ok, intent} <- Protocol.migration(plan),
         {:ok, row} <- GoodBase.Repo.transact(fn -> Store.verify_deploy(intent) end),
         count when is_integer(count) <- Ledger.receipt(row, "migrate") do
      :ok
    else
      _ -> raise "current signed host migration required"
    end
  end

  defp migrate_target(target, provision?) do
    case Storage.status(target) do
      :unprovisioned when provision? ->
        create_schema!(target)
        run_migrations!(target)
        :created

      :pending ->
        run_migrations!(target)
        :migrated

      status ->
        require_ready!(status, target)
        :unchanged
    end
  end

  # Both IDs passed Ecto.UUID.cast/1, so the comment holds only hex digits and dashes.
  # sobelow_skip ["SQL.Query"]
  defp create_schema!(%{repo: repo} = target) do
    pin = "#{@schema}:#{target.target_id}:#{target.epoch}"

    {:ok, _} =
      repo.transact(fn ->
        repo.query!("CREATE SCHEMA #{@schema}", [], log: false)
        repo.query!("COMMENT ON SCHEMA #{@schema} IS '#{pin}'", [], log: false)
        {:ok, pin}
      end)
  end

  defp run_migrations!(target) do
    path = Application.app_dir(:goodbase_observability, "priv/observability/migrations")
    Migrator.run(target.repo, path, :up, all: true, prefix: @schema, log: false)
    require_ready!(Storage.status(target), target)
  end

  defp require_ready!(status, target \\ nil)
  defp require_ready!(:ready, _), do: :ok

  defp require_ready!(status, target), do: raise(explain(status, target && target.repo))

  defp found_pin(repo) do
    sql = "SELECT obj_description(oid, 'pg_namespace') FROM pg_namespace WHERE nspname = $1"

    case repo.query(sql, [@schema], log: false) do
      {:ok, %{rows: [[comment]]}} when is_binary(comment) ->
        case String.split(comment, ":") do
          [@schema, id, epoch] -> " The schema holds target_id #{id} and epoch #{epoch}."
          _ -> " Its schema comment is #{inspect(comment)}."
        end

      _ ->
        ""
    end
  end

  @doc "Runs `fun` with `repo` started, reusing it when it already runs."
  @spec with_repo(module(), (-> result)) :: result when result: term()
  def with_repo(repo, fun) do
    if Process.whereis(repo) do
      fun.()
    else
      {:ok, result, _} = Migrator.with_repo(repo, fn _ -> fun.() end)
      result
    end
  end
end
