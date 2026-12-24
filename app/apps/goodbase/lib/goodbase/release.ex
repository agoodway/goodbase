defmodule GoodBase.Release do
  @moduledoc """
  Tasks run from a release, where Mix is not available.

      bin/goodbase eval "GoodBase.Release.migrate()"

  `migrate/0` runs pending migrations for every discovered Ecto repo, provisions
  OAuth (a no-op when `GoodBase.Oauth` is disabled), and runs any configured
  post-migrate tasks. Coordinated installations require signed intent at migration and
  signed fleet evidence via bin/postdeploy after replacement. Standalone
  installations synchronize plugin activation after replacement with

      bin/goodbase eval "GoodBase.Release.sync_plugins!()"

  `bin/create-superadmin EMAIL` creates the first superadmin of a new installation
  and prints a sign-in link (`create_superadmin!/0`).

  Migrations come from every app that lists the repo in its `:ecto_repos`
  env and has a `priv/repo/migrations` directory, so another umbrella app
  with its own tables sets `config :my_app, ecto_repos: [GoodBase.Repo]` (or
  lists its own `Ecto.Repo` module).

  Additional post-migrate hooks can be registered via keyword-merged
  `config :goodbase, :extra_release_tasks` (`key: false` removes an entry) or
  `config :goodbase, GoodBase.Release, post_migrate: [{MyApp.Release, :run}]`.
  Repos can be excluded from `repos/0` via
  `config :goodbase, GoodBase.Release, exclude_repos: [MyApp.ReadOnlyRepo]`.
  """

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Scope
  alias GoodBase.DataMigration.Consumers.PluginSync
  alias GoodBase.DataMigration.{Dispatcher, Runner, Store}
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Provisioning
  alias GoodBase.Plugins.{Deployment, Runtime}
  alias GoodBase.Release.{Ledger, Protocol}
  alias GoodBase.Repo
  alias GoodBase.Settings
  alias GoodBase.Setup.Step
  alias GoodBase.Vault
  alias GoodBase.Vault.{Reencrypt, Server}

  @app :goodbase

  @doc """
  Runs pending migrations for all discovered repos, provisions OAuth scopes and
  clients, and runs configured post-migrate tasks.
  """
  @spec migrate() :: :ok
  def migrate do
    load_app()

    plan = Deployment.plan!()

    if Protocol.standalone?() do
      Deployment.serialize!(plan, fn -> standalone_migrate(plan) end)
    else
      true = Repo in repos()
      {:ok, intent} = Protocol.migration(plan)
      Deployment.serialize!(plan, fn -> coordinated_migrate(plan, intent) end)
    end
  end

  defp standalone_migrate(plan) do
    if Repo in repos(), do: Ledger.standalone!()
    Deployment.verify!(plan, :preflight)
    migrate_repos(plan)
    provision_oauth()
    run_post_migrate_tasks()
  end

  defp coordinated_migrate(plan, intent) do
    Deployment.verify!(plan, :preflight)
    row = Ledger.admit!(intent)

    unless Ledger.receipt(row, "migrate") do
      migrate_repos(plan)

      Ledger.once!(row, "oauth", fn ->
        :ok = provision_oauth()
        1
      end)

      GoodBase.CatalogContributions.with_installation!(fn -> run_hooks(row) end)

      {:ok, %{completed: count, pending: 0}} = Runner.run_phase(:pre_deploy, intent)
      Ledger.once!(row, "migrate", fn -> count end)
    end

    :ok
  end

  defp run_hooks(row) do
    for {task, index} <- Enum.with_index(post_migrate_tasks()) do
      Ledger.once!(row, "hook-#{index}", fn ->
        execute_post_migrate_task!(task)
        1
      end)
    end
  end

  defp migrate_repos(plan) do
    for repo <- repos() do
      paths = migration_paths(repo)
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, paths, :up, all: true))
    end

    Deployment.verify!(plan, :final)
  end

  @doc "Synchronizes a standalone installation after rollout."
  @spec sync_plugins!() :: map()
  def sync_plugins! do
    load_app()
    unless Protocol.standalone?(), do: raise("coordinated deployment required")
    plan = Deployment.plan!()

    Deployment.serialize!(plan, fn ->
      {:ok, statuses, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ledger.standalone!()
          Deployment.verify!(plan, :final)

          reconcile!()
        end)

      IO.puts("Plugin status #{inspect(statuses)}")
      statuses
    end)
  end

  defp reconcile! do
    case PluginSync.reconcile() do
      {:ok, %{plugins: statuses}} ->
        statuses

      {:retry, _} ->
        raise "installation lock busy, retry plugin sync"

      {:error, %{plugins: statuses}} ->
        IO.puts("Plugin status #{inspect(statuses)}")
        raise "plugin reconciliation blocked"

      _ ->
        raise "plugin reconciliation blocked"
    end
  end

  @doc "Run signed post-rollout work and return a redacted report."
  @spec postdeploy(keyword() | map()) :: {:ok | :retry | :error, map()}
  def postdeploy(opts) do
    load_app()
    plan = Deployment.plan!()

    with true <- Repo in repos(),
         {:ok, intent} <- Protocol.verify(Map.new(opts), "postdeploy", plan) do
      guarded_postdeploy(plan, intent)
    else
      {:error, identity} -> report(identity, :blocked, 0, :invalid_intent)
      _ -> report(%{}, :blocked, 0)
    end
  rescue
    _ -> report(%{}, :blocked, 0)
  end

  defp guarded_postdeploy(plan, intent) do
    Deployment.serialize!(plan, fn ->
      verified_postdeploy(plan, intent)
    end)
  rescue
    e in RuntimeError ->
      status = if e.message == "another plugin deployment is running", do: :busy, else: :blocked
      report(intent, status, 0)

    _ ->
      report(intent, :blocked, 0)
  end

  defp verified_postdeploy(plan, intent) do
    with {:ok, row} <- Repo.transact(fn -> Store.verify_deploy(intent) end),
         count when is_integer(count) <- Ledger.receipt(row, "migrate") do
      Deployment.verify!(plan, :final)

      case Ledger.receipt(row, "postdeploy") do
        nil -> run_postdeploy(row, intent)
        completed -> report(intent, :ok, completed)
      end
    else
      {:error, :stale_deployment} -> report(intent, :stale, 0)
      _ -> report(intent, :blocked, 0)
    end
  end

  defp run_postdeploy(row, intent) do
    Ledger.once!(row, "postdeploy_started", fn -> 0 end)

    {{tag, phase}, plugins} =
      PluginSync.with_report(fn -> Runner.run_phase(:post_deploy, intent) end)

    pending = phase.pending + length(phase.failures)

    case {tag, phase.pending} do
      {:ok, 0} ->
        {:ok, _} = Runner.run_phase(:background, intent)
        {:ok, _} = Runner.run_phase(:cleanup, intent)
        {:ok, _} = Dispatcher.enqueue_pending()
        Ledger.once!(row, "postdeploy", fn -> phase.completed end)
        report(intent, :ok, phase.completed)

      {:retry, _} ->
        report(intent, :busy, phase.completed, :retry, pending)

      _ ->
        reason = if match?({:error, _}, plugins), do: :plugin_blocked, else: :migration_blocked
        report(intent, :blocked, phase.completed, reason, pending)
    end
  end

  defp report(intent, status, completed, reason \\ :deployment_blocked, pending \\ 1) do
    {code, report} =
      Protocol.result(Protocol.identity(intent), status, completed, reason, pending)

    tag =
      case code do
        0 -> :ok
        75 -> :retry
        1 -> :error
      end

    {tag, report}
  end

  @doc "Release entry point for bin/postdeploy."
  @spec postdeploy!() :: no_return()
  def postdeploy!, do: postdeploy_cli!()

  @doc "Emit the final result after the temporary repository has stopped."
  @spec postdeploy_cli!() :: no_return()
  def postdeploy_cli! do
    {tag, report} = System.argv() |> Protocol.parse() |> postdeploy()
    IO.puts(JSON.encode!(report))
    System.halt(Map.fetch!(%{ok: 0, retry: 75, error: 1}, tag))
  end

  @doc "Read packaged metadata or durable deployment receipts."
  @spec data_migrations!() :: :ok
  def data_migrations! do
    load_app()

    result =
      case System.argv() do
        ["plan"] ->
          Protocol.plan(Deployment.plan!())

        ["shutdown"] ->
          catalog = Deployment.catalog!()
          %{shutdown_ms: Runtime.shutdown_ms!(catalog)}

        ["status"] ->
          {:ok, status, _} = Ecto.Migrator.with_repo(Repo, fn _ -> Ledger.status() end)
          status

        _ ->
          raise ArgumentError, "expected plan or status"
      end

    IO.puts(JSON.encode!(result))
  end

  @doc "Checks packaged history and exact deployed plugin versions without migrating."
  @spec check_plugins!() :: String.t()
  def check_plugins! do
    load_app()
    fingerprint = Deployment.verify!(Deployment.plan!(), :final)
    IO.puts(fingerprint)
    fingerprint
  end

  @doc """
  Release entry point for `bin/setup-check [--json] [--only KEY]`: prints the
  setup report and halts with the exit code described in
  `Mix.Tasks.Goodbase.Setup`. Saves the results the admin banner reads.
  """
  @spec check_setup!() :: no_return()
  def check_setup! do
    {opts, _args, _invalid} =
      OptionParser.parse(System.argv(), strict: [json: :boolean, only: :string])

    setup!([check: true] ++ opts)
  end

  @doc """
  Runs `setup/1` from a release and halts with its exit code. Without
  `check: true` it runs every pending `:auto` step as the superadmin `:as`:

      bin/goodbase eval 'GoodBase.Release.setup!(as: "admin@example.com")'

  Starts only what providers read: the repo, the HTTP client, the vault, and
  each Phoenix endpoint of the release with `server: false`, so providers can
  build URLs without serving HTTP. With `json: true`, logs go to stderr.
  """
  @spec setup!(keyword()) :: no_return()
  def setup!(opts) do
    code =
      with_setup_logs(opts, fn ->
        load_app()
        {:ok, _} = Application.ensure_all_started(:req)

        {:ok, {code, output}, _} =
          Ecto.Migrator.with_repo(Repo, fn _repo ->
            start_vault()
            start_url_endpoints()
            setup(opts)
          end)

        IO.puts(output)
        code
      end)

    System.halt(code)
  end

  @doc """
  Runs `fun` with the default log handler writing to stderr when
  `opts[:json]` is set, so stdout carries only the JSON object. Logs keep
  their level and format, and text mode leaves them where they were.
  """
  @spec with_setup_logs(keyword(), (-> result)) :: result when result: term()
  def with_setup_logs(opts, fun) do
    case opts[:json] && :logger.get_handler_config(:default) do
      {:ok, %{module: :logger_std_h, config: %{type: :standard_io}} = config} ->
        put_log_device(config, :standard_error)

        try do
          fun.()
        after
          put_log_device(config, :standard_io)
        end

      _ ->
        fun.()
    end
  end

  # logger_std_h cannot change its device in place, so the handler is re-added.
  defp put_log_device(config, type) do
    :ok = :logger.remove_handler(:default)
    handler = config |> Map.drop([:id, :module]) |> Map.update!(:config, &%{&1 | type: type})
    :ok = :logger.add_handler(:default, :logger_std_h, handler)
  end

  # Phoenix merges application config over start options, so `server: false`
  # goes into the env. The release's running nodes keep serving HTTP.
  defp start_url_endpoints do
    {:ok, _} = Application.ensure_all_started(:phoenix)

    for {app, _, _} <- Application.loaded_applications(),
        {mod, config} <- Application.get_all_env(app),
        phoenix_endpoint?(mod) and Keyword.keyword?(config) do
      Application.put_env(app, mod, Keyword.put(config, :server, false))

      case mod.start_link([]) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end

    :ok
  end

  defp phoenix_endpoint?(mod) do
    is_atom(mod) and String.starts_with?(Atom.to_string(mod), "Elixir.") and
      Code.ensure_loaded?(mod) and function_exported?(mod, :__sockets__, 0) and
      function_exported?(mod, :url, 0)
  end

  @doc """
  Checks every setup provider, saves the results, and unless `check: true`
  runs each pending `:auto` step as the superadmin whose email is `:as`,
  repeating while fixes uncover new `:auto` steps. Returns the exit code and
  the text, or JSON with `json: true`, to print. Needs a running repo.

  Options: `:check`, `:as`, `:only` (a provider key) and `:json`. The exit
  code and JSON format are documented in `Mix.Tasks.Goodbase.Setup`.
  """
  @spec setup(keyword()) :: {0 | 1, String.t()}
  def setup(opts) do
    check? = Keyword.get(opts, :check, false)
    strict? = System.get_env("GOODBASE_SETUP_STRICT") == "1"
    only = opts[:only] && to_string(opts[:only])
    result = %{mode: if(check?, do: "check", else: "fix"), strict: strict?}

    with {:ok, scope} <- setup_scope(check?, opts[:as]),
         {:ok, report, fixes} <- setup_pass(scope, only, check?, MapSet.new(), []) do
      pending = GoodBase.Setup.pending(report)

      code = setup_code(report, pending, fixes, check?, strict?)

      result = Map.merge(result, %{report: report, pending: pending, fixes: fixes, error: nil})
      {code, render_setup(result, opts, scope)}
    else
      {:error, message} ->
        result = Map.merge(result, %{report: [], pending: [], fixes: [], error: message})
        {1, render_setup(result, opts, nil)}
    end
  end

  # A check that ended in :error, such as a crash, hides the :auto steps a
  # fix run should have reached, so it fails the run outside --check.
  defp setup_code(report, pending, fixes, check?, strict?) do
    errored? =
      Enum.any?(report, fn %{steps: steps} -> Enum.any?(steps, &(&1.status == :error)) end)

    cond do
      Enum.any?(fixes, &match?({_, _, {:error, _}}, &1)) -> 1
      not check? and errored? -> 1
      check? and strict? and pending != [] -> 1
      true -> 0
    end
  end

  defp setup_scope(true, _email), do: {:ok, nil}
  defp setup_scope(false, nil), do: {:ok, nil}

  defp setup_scope(false, email) do
    scope = email |> to_string() |> Accounts.get_user_by_email() |> Scope.for_user()

    if Scope.superadmin?(scope),
      do: {:ok, scope},
      else: {:error, "#{email} is not a superadmin"}
  end

  defp setup_pass(scope, only, check?, tried, fixes) do
    full = GoodBase.Setup.refresh()
    report = if only, do: Enum.filter(full, &(Atom.to_string(&1.key) == only)), else: full

    todo =
      for {key, %Step{action: :auto} = step} <- GoodBase.Setup.pending(report),
          not check?,
          not MapSet.member?(tried, {key, step.id}),
          do: {key, step}

    cond do
      only && report == [] ->
        known = Enum.map_join(full, ", ", &Atom.to_string(&1.key))
        {:error, "unknown setup provider #{only} (configured: #{known})"}

      todo == [] ->
        {:ok, report, Enum.reverse(fixes)}

      true ->
        ran = Enum.map(todo, fn {key, step} -> {key, step, run_fix(scope, key, step.id)} end)
        fixes = Enum.reverse(ran, fixes)
        tried = Enum.into(todo, tried, fn {key, step} -> {key, step.id} end)

        if Enum.any?(ran, &match?({_, _, :ok}, &1)),
          do: setup_pass(scope, only, check?, tried, fixes),
          else: {:ok, report, Enum.reverse(fixes)}
    end
  end

  defp run_fix(scope, key, step_id) do
    case GoodBase.Setup.run(scope, key, step_id, %{}) do
      :ok -> :ok
      {:error, reason} when is_atom(reason) -> {:error, Atom.to_string(reason)}
      {:error, _} -> {:error, "provider_failed"}
    end
  end

  defp render_setup(result, opts, scope) do
    if opts[:json] do
      result |> setup_json() |> JSON.encode!()
    else
      setup_text(result, opts[:as] == nil and scope == nil)
    end
  end

  defp setup_json(result) do
    %{
      version: 1,
      mode: result.mode,
      strict: result.strict,
      error: result.error,
      providers:
        for %{key: key, label: label, steps: steps} <- result.report do
          %{key: Atom.to_string(key), label: label, steps: Enum.map(steps, &step_json/1)}
        end,
      pending:
        for({key, step} <- result.pending, do: %{provider: Atom.to_string(key), step: step.id}),
      fixes:
        for {key, step, outcome} <- result.fixes do
          error = if outcome == :ok, do: nil, else: elem(outcome, 1)
          %{provider: Atom.to_string(key), step: step.id, ok: outcome == :ok, error: error}
        end
    }
  end

  defp step_json(%Step{} = step) do
    {action, link} =
      case step.action do
        :auto -> {"auto", nil}
        {:link, path} -> {"link", path}
        _ -> {nil, nil}
      end

    %{
      id: step.id,
      label: step.label,
      status: Atom.to_string(step.status),
      required: step.required,
      detail: step.detail,
      action: action,
      link: link
    }
  end

  defp setup_text(%{error: message}, _hint?) when is_binary(message),
    do: "Setup failed: #{message}"

  defp setup_text(result, hint?) do
    providers =
      for %{label: label, steps: steps} <- result.report do
        [label, "\n" | Enum.map(steps, &step_line/1)]
      end

    hint =
      if hint? and Enum.any?(result.fixes, &match?({_, _, {:error, "unauthorized"}}, &1)),
        do: "Pass --as EMAIL with a superadmin's email to run fixes.\n",
        else: []

    fixes = Enum.map(result.fixes, &fix_line/1)
    IO.iodata_to_binary([providers, fixes, hint, setup_summary(result)])
  end

  defp fix_line({key, step, :ok}), do: "Fixed #{key}/#{step.id}\n"

  defp fix_line({key, step, {:error, message}}),
    do: "Fix failed for #{key}/#{step.id}: #{message}\n"

  defp setup_summary(%{report: []}), do: "No setup providers are configured."

  defp setup_summary(%{pending: pending}) do
    case length(pending) do
      0 -> "Setup is complete."
      1 -> "1 required setup step needs attention."
      n -> "#{n} required setup steps need attention."
    end
  end

  defp step_line(%Step{} = step) do
    status = String.pad_trailing("[#{step.status}]", 10)
    optional = if step.required, do: "", else: " (optional)"
    detail = if step.detail, do: ": #{step.detail}", else: ""
    "  #{status}#{step.label}#{optional}#{detail}\n"
  end

  @doc "Rolls `repo` back to `version`."
  @spec rollback(module(), integer()) :: :ok
  def rollback(repo, version) do
    load_app()

    run = fn ->
      paths = migration_paths(repo)

      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn running ->
          rollback_range!(running, paths, :down, to: version)
        end)

      :ok
    end

    unless Protocol.standalone?(), do: raise("coordinated deployment required")
    if Repo in repos(), do: Deployment.rollback!(Deployment.plan!(), run), else: run.()
  end

  @doc "Rejects a range crossing an irreversible migration before executing its first down."
  def rollback_range!(repo, paths, :down, opts) do
    barriers =
      Application.get_env(:goodbase, __MODULE__, []) |> Keyword.get(:irreversible_migrations, [])

    if repo == GoodBase.Repo and barriers != [] do
      applied = for {:up, v, name} <- Ecto.Migrator.migrations(repo, paths, opts), do: {v, name}
      floor = rollback_floor(applied, opts)

      reject_barriers!(barriers, applied, floor)
    end

    Ecto.Migrator.run(repo, paths, :down, opts)
  end

  defp reject_barriers!(barriers, applied, floor) do
    for v <- barriers, v >= floor, List.keymember?(applied, v, 0) do
      raise "rollback crosses irreversible migration #{v}"
    end
  end

  defp rollback_floor(applied, opts) do
    cond do
      opts[:all] ->
        0

      opts[:to] ->
        opts[:to]

      opts[:to_exclusive] ->
        opts[:to_exclusive] + 1

      true ->
        applied
        |> Enum.reject(fn {_, name} -> name == "** FILE NOT FOUND **" end)
        |> Enum.reverse()
        |> Enum.take(opts[:step])
        |> Enum.map(&elem(&1, 0))
        |> Enum.min(fn -> :infinity end)
    end
  end

  @doc """
  Returns all `Ecto.Repo` modules listed in `:ecto_repos` across loaded
  applications, placing `GoodBase.Repo` first followed by the rest sorted by
  module name.

  Honors `config :goodbase, GoodBase.Release, exclude_repos: [...]`.
  """
  @spec repos() :: [module()]
  def repos do
    excluded =
      @app
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:exclude_repos, [])

    discovered =
      for {app, _description, _version} <- Application.loaded_applications(),
          repo <- Application.get_env(app, :ecto_repos, []),
          is_atom(repo) and repo not in excluded,
          do: repo

    unique = Enum.uniq(discovered)
    {primary, rest} = Enum.split_with(unique, &(&1 == GoodBase.Repo))
    primary ++ Enum.sort(rest)
  end

  @doc """
  The migration directories for `repo` across every loaded app whose
  `:ecto_repos` env lists it, `:goodbase`'s first and the rest by app name.

  Resolves each repo's migrations path following `Ecto.Migrator.migrations_path/1`
  (honoring a configured repo `:priv` option, or `priv/<repo_name>/migrations`
  otherwise, which is `priv/repo/migrations` for `GoodBase.Repo`). Apps without
  the directory are skipped.
  """
  @spec migration_paths(module()) :: [String.t()]
  def migration_paths(repo) do
    for record <- GoodBase.DomainExtensions.entries(GoodBase.Plugins, :admitted, :extra_plugins),
        is_map(record),
        is_atom(record[:app]) do
      _ = Application.load(record.app)
    end

    apps =
      for {app, _description, _version} <- Application.loaded_applications(),
          repo in Application.get_env(app, :ecto_repos, []),
          do: app

    {first, rest} = Enum.split_with(apps, &(&1 == @app))

    for app <- first ++ Enum.sort(rest),
        path <- app_migration_paths(app, repo),
        File.dir?(path),
        do: path
  end

  defp app_migration_paths(app, repo) do
    case custom_repo_priv(app, repo) do
      custom_priv when is_binary(custom_priv) ->
        case :code.lib_dir(app) do
          {:error, _} -> []
          lib_dir -> [Path.join([to_string(lib_dir), custom_priv, "migrations"])]
        end

      _ ->
        repo_dir = repo |> Module.split() |> List.last() |> Macro.underscore()

        for priv_dir <- priv_dirs(app) do
          Path.join([priv_dir, repo_dir, "migrations"])
        end
    end
  end

  defp custom_repo_priv(app, repo) do
    case Application.get_env(app, repo, []) do
      config when is_list(config) ->
        Keyword.get(config, :priv) || loaded_repo_priv(app, repo)

      _ ->
        loaded_repo_priv(app, repo)
    end
  end

  defp loaded_repo_priv(app, repo) do
    if Code.ensure_loaded?(repo) and function_exported?(repo, :config, 0) do
      config = repo.config()
      if config[:otp_app] == app, do: config[:priv]
    end
  end

  @doc """
  Inserts the OAuth scopes and the clients in the configuration: the
  introspection, web, native and confidential clients, and the shared loopback
  client when `provision_local_client` is on. The MCP scopes are included only
  while MCP is on. Safe to run again. Does nothing when `GoodBase.Oauth` is
  disabled. Raises when a client conflicts with the configuration.
  """
  @spec provision_oauth() :: :ok
  def provision_oauth do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(GoodBase.Repo, fn _repo -> Provisioning.provision() end)

    case result do
      :ok -> :ok
      {:error, reason} -> raise "OAuth provisioning failed: #{reason}"
    end
  end

  @doc "Release entry point for bin/create-superadmin."
  @spec create_superadmin!() :: no_return()
  def create_superadmin! do
    result =
      case System.argv() do
        [email] -> create_superadmin(email)
        [email, account_name] -> create_superadmin(email, account_name)
        _ -> {:error, "Usage: bin/create-superadmin EMAIL [ACCOUNT_NAME]"}
      end

    case result do
      {:ok, message} ->
        IO.puts(message)
        System.halt(0)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc """
  Creates the installation's first superadmin with
  `GoodBase.Accounts.create_first_superadmin/2` and returns text with a one-time
  sign-in link. Run it again with the same email for a new link. The account is
  named after the product unless `account_name` is given.
  """
  @spec create_superadmin(String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def create_superadmin(email, account_name \\ nil) do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(Repo, fn _repo ->
        start_release_settings_cache()

        with {:ok, user} <-
               Accounts.create_first_superadmin(email, account_name || Settings.get("brand:name")) do
          {:ok, user, Accounts.create_sign_in_link(user, Oauth.issuer())}
        end
      end)

    case result do
      {:ok, user, {:ok, link}} ->
        {:ok,
         "#{user.email} is a superadmin. Sign in with this one-time link, or run this again if it has expired:\n\n  #{link}\n"}

      {:ok, user, {:error, :no_email_login}} ->
        {:ok,
         "#{user.email} is a superadmin. Email login is disabled, so sign in with an enabled method."}

      {:error, reason} ->
        {:error, "No superadmin was created: #{format_superadmin_error(reason)}"}
    end
  end

  defp format_superadmin_error(:superadmin_exists),
    do: "a superadmin already exists. Ask them to grant access at /admin/users."

  defp format_superadmin_error(:unconfirmed_user),
    do: "this address has an unconfirmed sign-up. Use a new address or a confirmed user."

  defp format_superadmin_error(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  defp format_superadmin_error(reason), do: inspect(reason)

  defp start_release_settings_cache do
    ensure_hooks_published()

    unless Process.whereis(Settings.Cache) do
      {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)

      {:ok, _} =
        Supervisor.start_link([{Phoenix.PubSub, name: GoodBase.PubSub}, Settings.Cache],
          strategy: :one_for_one
        )
    end

    :ok
  end

  @doc """
  Re-encrypts the stored values of `namespace` (default `:all`) with each
  namespace's active key, after a key rotation. Starts the repo and the
  vault, prints and returns the number of values rewritten per namespace.

      bin/goodbase eval "GoodBase.Release.vault_reencrypt()"
      bin/goodbase eval 'GoodBase.Release.vault_reencrypt("webhooks.signing_secrets")'

  Run it until it rewrites nothing, check `vault_status/0`, then remove the
  old key.
  """
  @spec vault_reencrypt(Vault.namespace() | :all) :: %{
          Vault.namespace() => non_neg_integer()
        }
  def vault_reencrypt(namespace \\ :all) do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(Repo, fn _repo ->
        start_vault()
        Reencrypt.run(namespace)
      end)

    case result do
      {:ok, counts} ->
        for {ns, count} <- Enum.sort(counts),
            do: IO.puts("Re-encrypted #{count} values in vault namespace #{ns}")

        counts

      {:error, reason} ->
        raise "Vault re-encryption failed: #{format_vault_error(reason)}"
    end
  end

  @doc """
  Prints and returns how many stored values each key ID wrote, per vault
  namespace. `:unknown` counts values whose key is not in the keyring.

      bin/goodbase eval "GoodBase.Release.vault_status()"
  """
  @spec vault_status() :: %{Vault.namespace() => Reencrypt.counts()}
  def vault_status do
    load_app()

    {:ok, {status, active}, _} =
      Ecto.Migrator.with_repo(Repo, fn _repo ->
        start_vault()
        status = Reencrypt.status(:all)
        {status, Map.new(status, fn {ns, _} -> {ns, Vault.status(ns).active} end)}
      end)

    for {ns, counts} <- Enum.sort(status) do
      key = active[ns] || "none"
      IO.puts("Vault namespace #{ns} (active key #{key}): #{inspect(counts)}")
    end

    status
  end

  defp ensure_hooks_published do
    if :persistent_term.get(GoodBase.Hooks, nil) == nil, do: GoodBase.Hooks.validate!()
  end

  defp start_vault do
    ensure_hooks_published()

    case Server.start_link([]) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  defp format_vault_error({namespace, %{__exception__: true} = error}),
    do: "#{namespace}: #{Exception.message(error)}"

  defp format_vault_error({namespace, reason}) when is_binary(namespace),
    do: "#{namespace}: #{inspect(reason)}"

  defp format_vault_error(%{__exception__: true} = error), do: Exception.message(error)
  defp format_vault_error(problems) when is_list(problems), do: Enum.join(problems, "; ")
  defp format_vault_error(reason), do: inspect(reason)

  @doc """
  Returns the ordered, deduplicated list of `{module, function, args}` tuples
  configured under `:extra_release_tasks` and
  `config :goodbase, GoodBase.Release, post_migrate: [...]`.

  Accepts `{Mod, :fun}` (normalized to `{Mod, :fun, []}`) or `{Mod, :fun, args}`.
  Raises `ArgumentError` if an entry is malformed.
  """
  @spec post_migrate_tasks() :: [{module(), atom(), [term()]}]
  def post_migrate_tasks do
    extra =
      @app
      |> Application.get_env(:extra_release_tasks, [])
      |> normalize_extra_tasks()

    configured =
      @app
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:post_migrate, [])
      |> normalize_task_list()

    Enum.uniq(extra ++ configured)
  end

  @doc """
  Runs each task returned by `post_migrate_tasks/0` inside
  `Ecto.Migrator.with_repo(GoodBase.Repo, ...)`.

  Each task must return `:ok` or `{:ok, _}`; any other return value raises so
  a failing release task halts deployment loudly.
  """
  @spec run_post_migrate_tasks() :: :ok
  def run_post_migrate_tasks do
    load_app()

    case post_migrate_tasks() do
      [] ->
        :ok

      tasks ->
        {:ok, :ok, _} =
          Ecto.Migrator.with_repo(GoodBase.Repo, fn _repo -> execute_tasks!(tasks) end)

        :ok
    end
  end

  defp execute_tasks!(tasks) do
    GoodBase.CatalogContributions.with_installation!(fn ->
      Enum.each(tasks, &execute_post_migrate_task!/1)
    end)
  end

  defp execute_post_migrate_task!({mod, fun, args} = mfa) do
    case apply(mod, fun, args) do
      :ok ->
        :ok

      {:ok, _} ->
        :ok

      other ->
        raise "Release post-migrate task #{inspect(mfa)} failed: #{inspect(other)}"
    end
  end

  defp normalize_extra_tasks(entries) when is_list(entries) do
    entries
    |> Keyword.values()
    |> Enum.flat_map(fn
      val when val in [nil, false] -> []
      list when is_list(list) -> normalize_task_list(list)
      entry -> [normalize_task!(entry)]
    end)
  end

  defp normalize_extra_tasks(other) do
    raise ArgumentError,
          "expected :extra_release_tasks to be a keyword list, got: #{inspect(other)}"
  end

  defp normalize_task_list(entries) when is_list(entries) do
    entries
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.map(&normalize_task!/1)
  end

  defp normalize_task_list(other) do
    raise ArgumentError, "expected :post_migrate to be a list, got: #{inspect(other)}"
  end

  defp normalize_task!({mod, fun}) when is_atom(mod) and is_atom(fun), do: {mod, fun, []}

  defp normalize_task!({mod, fun, args})
       when is_atom(mod) and is_atom(fun) and is_list(args),
       do: {mod, fun, args}

  defp normalize_task!(other) do
    raise ArgumentError,
          "expected release task {Module, :fun} or {Module, :fun, args}, got: #{inspect(other)}"
  end

  defp priv_dirs(app) do
    case :code.priv_dir(app) do
      {:error, _} -> []
      dir -> [to_string(dir)]
    end
  end

  # `bin/goodbase eval` loads only what the code loads, so other apps of the
  # release are loaded here for `repos/0` and `migration_paths/1` to see their env.
  defp load_app do
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)

    for dir <- :code.get_path(),
        file <- Path.wildcard(Path.join(to_string(dir), "*.app")) do
      file |> Path.basename(".app") |> String.to_atom() |> Application.load()
    end
  end
end
