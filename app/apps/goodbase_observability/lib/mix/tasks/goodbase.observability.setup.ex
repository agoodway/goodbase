defmodule Mix.Tasks.Goodbase.Observability.Setup do
  @shortdoc "Turn Observability on for development"

  @moduledoc """
  Turns Observability on for development, with its storage in the app's own
  database. Run it from `app/`:

      mix goodbase.observability.setup

  Then restart the server. Mix only finds tasks of selected apps, so an alias in
  the umbrella's `mix.exs` selects this one until `app/user_apps.exs` does.

  The command:

    1. selects `:goodbase_observability` in `app/user_apps.exs`;
    2. admits the plugin in `app/config/user_app.exs` and, for `:dev` only,
       turns collection on with a new target ID and epoch;
    3. creates the pinned `goodbase_observability` schema in the development
       database and applies its migrations;
    4. activates the plugin installation.

  It checks the database before it writes a file. Running it again keeps the
  target, the epoch and any recorded history, and says what was already done.
  It refuses a schema that belongs to another target, a fenced target and a
  separate observability database (`OBSERVABILITY_STORAGE=database`), which
  keeps the manual steps in `apps/goodbase_observability/README.md`.
  `--continued` is internal: the command passes it to itself after it changes
  the app selection.
  """

  use Mix.Task

  alias GoodBase.Observability
  alias GoodBase.Observability.{Release, Storage}
  alias GoodBase.Plugins.Host

  @requirements ["app.config"]
  @app :goodbase_observability
  @plugin "goodbase.observability"
  @umbrella_apps "umbrella_apps.exs"

  @admission """
  config :goodbase, :extra_plugins,
    observability: %{
      id: "goodbase.observability",
      app: :goodbase_observability,
      entry: GoodBase.Observability.Plugin,
      activation: :installation,
      grants: [],
      placements: %{"metrics" => :web},
      allowed_kinds: [:workload_source, :runtime, :admin_router, :admin_navigation]
    }
  """

  @impl Mix.Task
  def run(args) do
    Logger.configure(level: :warning)
    {opts, _} = OptionParser.parse!(args, strict: [continued: :boolean])
    root = File.cwd!()

    unless File.exists?(Path.join(root, @umbrella_apps)) do
      Mix.raise("Run mix goodbase.observability.setup from the umbrella root, app/.")
    end

    unless Mix.env() == :dev do
      Mix.raise(
        "mix goodbase.observability.setup sets up development, but MIX_ENV is #{Mix.env()}. " <>
          "For a release that shares the app's database, set OBSERVABILITY_TARGET_ID and " <>
          "OBSERVABILITY_EPOCH, then run bin/goodbase eval " <>
          "'IO.inspect(GoodBase.Observability.Release.setup())'."
      )
    end

    if opts[:continued], do: finish(), else: start(root)
  end

  defp start(root) do
    Mix.shell().info("Setting up Observability for development.\n")
    target = preflight!()
    selected = select_app(root)
    configured = configure(root, target)
    Enum.each([selected, configured], &report/1)

    if selected == :unchanged_selection and match?({:unchanged_config, _}, configured) and
         Application.get_env(:goodbase, :active_apps) == file_selection(root) do
      finish()
    else
      continue_in_selection(root)
    end
  end

  # Reads only. Every refusal happens here, before a file changes.
  defp preflight! do
    opts = Application.get_env(@app, Observability, [])

    if Release.separate_database?(), do: Mix.raise(Release.explain(:separate_database))

    {target_id, epoch} = ids!(opts)
    put_target(opts, target_id, epoch)

    case Storage.resolve() do
      {:ok, _} -> :ok
      {:error, _} -> Mix.raise(Release.configuration_problem())
    end

    database!()
    %{target_id: target_id, epoch: epoch}
  end

  defp ids!(opts) do
    case {opts[:target_id], opts[:epoch]} do
      {nil, nil} ->
        case {System.get_env("OBSERVABILITY_TARGET_ID"), System.get_env("OBSERVABILITY_EPOCH")} do
          {id, epoch} when is_binary(id) and is_binary(epoch) -> {id, epoch}
          {nil, nil} -> {Ecto.UUID.generate(), Ecto.UUID.generate()}
          _ -> Mix.raise(partial_ids("OBSERVABILITY_TARGET_ID and OBSERVABILITY_EPOCH"))
        end

      {id, epoch} when is_binary(id) and is_binary(epoch) ->
        {id, epoch}

      _ ->
        Mix.raise(partial_ids("target_id and epoch in app/config/user_app.exs"))
    end
  end

  defp partial_ids(where) do
    "Only one of #{where} is set. A target needs both. Restore the missing one, or remove " <>
      "both to start a new target, then run this command again."
  end

  defp put_target(opts, target_id, epoch) do
    Application.put_env(
      @app,
      Observability,
      Keyword.merge(opts, target_id: target_id, epoch: epoch)
    )
  end

  defp database! do
    {:ok, target} = Storage.resolve()
    name = database_name()

    result =
      Release.with_repo(GoodBase.Repo, fn ->
        if host_tables?() do
          status = Storage.status(target)
          {status, Release.explain(status, target.repo)}
        else
          :not_migrated
        end
      end)

    case result do
      {status, _} when status in [:unprovisioned, :pending, :ready] ->
        :ok

      {:wrong_target, explanation} ->
        Mix.raise(
          explanation <>
            " If #{name} is this app's database, put those IDs in the :dev block of " <>
            "app/config/user_app.exs and run this command again."
        )

      {_, explanation} ->
        Mix.raise(explanation)

      :not_migrated ->
        Mix.raise(
          "#{name} has no Goodbase tables. Run mix ecto.setup, then run this command again."
        )
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Mix.raise(Release.explain(:unavailable) <> " (#{database_name()}: #{error_code(error)})")
  end

  defp host_tables? do
    %{rows: [[present]]} =
      GoodBase.Repo.query!("SELECT to_regclass('public.accounts') IS NOT NULL", [], log: false)

    present
  end

  defp error_code(%Postgrex.Error{postgres: %{code: code}}), do: code
  defp error_code(_), do: "connection refused"

  defp database_name do
    config = GoodBase.Repo.config()
    "database #{config[:database]}"
  end

  ## app/user_apps.exs

  defp select_app(root) do
    path = Path.join(root, "user_apps.exs")

    cond do
      @app in file_selection(root) ->
        :unchanged_selection

      not File.exists?(path) ->
        write!(path, "[include: [:#{@app}]]\n")
        :selected

      true ->
        edit_selection!(root, path)
    end
  end

  # mix.exs loads GoodBase.UmbrellaApps outside every app, where Dialyzer can't see it.
  defp file_selection(root) do
    load_umbrella_apps(root)
    call = quote do: GoodBase.UmbrellaApps.active_apps(unquote(root), env: %{})
    {apps, _} = Code.eval_quoted(call)
    apps
  end

  defp load_umbrella_apps(root) do
    unless Code.ensure_loaded?(GoodBase.UmbrellaApps),
      do: Code.require_file(Path.join(root, @umbrella_apps))
  end

  defp edit_selection!(root, path) do
    source = File.read!(path)
    before = file_selection(root)

    with {:ok, closing, text} <- selection_point(source),
         edited = insert(source, closing, text),
         expected = Enum.sort([@app | before]),
         :ok <- write_checked(path, source, edited, fn -> file_selection(root) end, expected) do
      :selected
    else
      _ -> Mix.raise(manual_selection(path, before))
    end
  end

  # Only a literal keyword list can be edited in place. The app joins its :include
  # or :only list, or a new :include list when the file has neither.
  defp selection_point(source) do
    encoder = &{:ok, {:__block__, &2, [&1]}}

    case Code.string_to_quoted(source,
           columns: true,
           token_metadata: true,
           literal_encoder: encoder
         ) do
      {:ok, {:__block__, meta, [entries]}} when is_list(entries) ->
        lists =
          for {{:__block__, _, [key]}, {:__block__, meta, [apps]}} <- entries,
              key in [:include, :only] and is_list(apps),
              do: {meta, apps, ":#{@app}"}

        case lists do
          [] -> point(meta, entries, "include: [:#{@app}]")
          [{meta, apps, text}] -> point(meta, apps, text)
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp point(meta, entries, text) do
    case meta[:closing] do
      nil -> :error
      closing -> {:ok, closing, if(entries == [], do: text, else: ", " <> text)}
    end
  end

  defp insert(source, closing, text) do
    lines = String.split(source, "\n")
    {head, [line | tail]} = Enum.split(lines, closing[:line] - 1)
    {left, right} = String.split_at(line, closing[:column] - 1)
    edited = Enum.join(head ++ [left <> text <> right] ++ tail, "\n")
    if formatted?(source), do: format(edited), else: edited
  end

  defp formatted?(source), do: format(source) == source

  defp format(source), do: IO.iodata_to_binary([Code.format_string!(source), "\n"])

  defp manual_selection(path, before) do
    apps = Enum.uniq(before ++ [@app])
    {selection, _} = Code.eval_file(path)

    if @app in Keyword.get(selection, :exclude, []) do
      "#{display(path)} excludes :#{@app}, so it was left unchanged. Remove it from " <>
        ":exclude and run this command again. Nothing else was changed."
    else
      """
      #{display(path)} isn't a plain keyword list, so it was left unchanged. Replace its \
      contents with

          [only: #{inspect(apps)}]

      and run this command again. Nothing else was changed.\
      """
    end
  end

  ## app/config/user_app.exs

  defp configure(root, target) do
    path = Path.join([root, "config", "user_app.exs"])
    current = Application.get_env(@app, Observability, [])
    own = own_settings!(path)
    admitted? = admitted?()
    collecting? = current[:enabled] == true and own[:target_id] == target.target_id

    if admitted? and collecting? do
      {:unchanged_config, target}
    else
      block = dev_block(unless(admitted?, do: @admission), unless(collecting?, do: target))
      source = if File.exists?(path), do: File.read!(path), else: ""
      edited = append(source, block)
      check = fn -> configured(root) end

      expected = %{
        admitted: true,
        enabled: true,
        target_id: target.target_id,
        epoch: target.epoch
      }

      case write_checked(path, source, edited, check, expected) do
        :ok -> {:configured, target, admitted?}
        {:error, found} -> Mix.raise(manual_config(path, block, found))
      end
    end
  end

  defp dev_block(admission, target) do
    settings =
      if target do
        """
        config :goodbase_observability, GoodBase.Observability,
          enabled: true,
          target_id: "#{target.target_id}",
          epoch: "#{target.epoch}"
        """
      end

    body =
      [admission, settings]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")
      |> String.replace(~r/^(?=.)/m, "  ")

    """
    # Observability, from mix goodbase.observability.setup. It runs in :dev only.
    # apps/goodbase_observability/README.md explains turning it on in a release.
    if config_env() == :dev do
    #{body}end
    """
  end

  defp own_settings!(path) do
    if File.exists?(path),
      do:
        get_in(Config.Reader.read!(path, env: :dev, target: :host), [@app, Observability]) || [],
      else: []
  rescue
    error ->
      Mix.raise("Can't read #{display(path)}: #{Exception.message(error)}. Fix it and run again.")
  end

  defp admitted? do
    :goodbase
    |> Application.get_env(:extra_plugins, [])
    |> Enum.any?(fn {_, record} -> is_map(record) and record[:id] == @plugin end)
  end

  defp append(source, block) do
    prefix =
      cond do
        source =~ ~r/^\s*import Config\b/m -> String.trim_trailing(source) <> "\n"
        String.trim(source) == "" -> "import Config\n"
        true -> "import Config\n\n" <> String.trim_trailing(source) <> "\n"
      end

    prefix <> "\n" <> block
  end

  defp configured(root) do
    config = Config.Reader.read!(Path.join([root, "config", "config.exs"]), env: :dev)
    settings = get_in(config, [@app, Observability]) || []
    plugins = get_in(config, [:goodbase, :extra_plugins]) || []

    %{
      admitted: Enum.any?(plugins, fn {_, r} -> is_map(r) and r[:id] == @plugin end),
      enabled: settings[:enabled],
      target_id: settings[:target_id],
      epoch: settings[:epoch]
    }
  end

  defp manual_config(path, block, found) do
    later =
      if found[:enabled] != true,
        do: " A file loaded after it, such as app/config/user_app.dev.exs, overrides enabled.",
        else: ""

    """
    Adding the settings to #{display(path)} didn't take effect, so the file was restored.#{later}
    Make the final configuration for :dev include these lines, then run this command again:

    #{block}\
    """
  end

  # Writes, re-reads through the real loader and restores the original on any mismatch.
  defp write_checked(path, source, edited, check, expected) do
    write!(path, edited)

    case safe(check) do
      ^expected ->
        :ok

      found ->
        if source == "", do: File.rm!(path), else: write!(path, source)
        {:error, found}
    end
  end

  defp safe(check) do
    check.()
  rescue
    error -> %{error: Exception.message(error)}
  end

  defp write!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  ## Report

  defp report(:unchanged_selection),
    do: line("app/user_apps.exs", "already selects :#{@app}")

  defp report(:selected), do: line("app/user_apps.exs", "selected :#{@app}")

  defp report({:unchanged_config, target}) do
    line("app/config/user_app.exs", "already admits the plugin and collects in :dev")
    line("", ids(target))
  end

  defp report({:configured, target, admitted?}) do
    what = if admitted?, do: "kept the plugin admission, ", else: "admitted the plugin and "
    line("app/config/user_app.exs", what <> "turned collection on, for :dev only")
    line("", "new " <> ids(target))
  end

  defp ids(target), do: "target_id #{target.target_id}, epoch #{target.epoch}"

  defp line(label, text) do
    Mix.shell().info(
      "  " <> String.pad_trailing(label, max(26, String.length(label) + 2)) <> text
    )
  end

  defp display(path), do: Path.join("app", Path.relative_to(path, File.cwd!()))

  ## Storage and installation, with the app selection and config now in effect

  defp continue_in_selection(root) do
    Mix.shell().info("\nCompiling with the new selection and settings…")
    env = [{"GOODBASE_APPS", nil}, {"GOODBASE_EXCLUDE_APPS", nil}, {"MIX_ENV", "dev"}]

    case System.cmd("mix", ["goodbase.observability.setup", "--continued"],
           cd: root,
           env: env,
           into: IO.stream(:stdio, :line),
           stderr_to_stdout: true
         ) do
      {_, 0} -> :ok
      {_, status} -> exit({:shutdown, status})
    end
  end

  defp finish do
    unless @app in Application.get_env(:goodbase, :active_apps, []),
      do:
        Mix.raise(
          "app/user_apps.exs doesn't select :#{@app}. Run this command without --continued."
        )

    settings = Application.get_env(@app, Observability, [])

    target =
      case Storage.resolve() do
        {:ok, target} -> target
        {:error, _} -> Mix.raise(Release.configuration_problem())
      end

    if settings[:enabled] != true do
      Mix.raise(
        "Collection is still off: config :goodbase_observability, GoodBase.Observability, " <>
          "enabled: true doesn't reach :dev. A file loaded after app/config/user_app.exs, " <>
          "such as app/config/user_app.dev.exs, sets it. Remove that setting and run again."
      )
    end

    unless GoodBaseWeb.Telemetry.enabled?() do
      Mix.raise(
        "Telemetry is off, so nothing is collected. Unset TELEMETRY_ENABLED (check app/.env " <>
          "files) or config :goodbase_web, GoodBaseWeb.Telemetry, enabled: false."
      )
    end

    host_migrated!()
    database = database_name()

    case setup!() do
      :created -> line(database, "created schema goodbase_observability and its tables")
      :migrated -> line(database, "applied pending goodbase_observability migrations")
      :unchanged -> line(database, "already has goodbase_observability storage")
    end

    line("", history(target))
    install!()
    workloads()

    Mix.shell().info("""

    Observability is on for development. Restart the server to start recording:

        mix phx.server

    Each minute is written once it closes, so the first one appears one to two
    minutes after the restart. Sign in as a superadmin and open /admin/observability.
    """)
  end

  defp host_migrated! do
    paths = GoodBase.Release.migration_paths(GoodBase.Repo)

    pending =
      Release.with_repo(GoodBase.Repo, fn ->
        for {:down, _, _} <- Ecto.Migrator.migrations(GoodBase.Repo, paths), do: 1
      end)

    if pending != [] do
      Mix.raise(
        "#{database_name()} has #{length(pending)} pending migrations. Run mix ecto.migrate, " <>
          "then run this command again."
      )
    end
  end

  defp setup! do
    Release.setup()
  rescue
    error in RuntimeError -> Mix.raise(error.message)
  end

  defp history(target) do
    sql = """
    SELECT count(DISTINCT minute), min(minute) FROM goodbase_observability.minutes
    WHERE epoch = $1::uuid
    """

    {:ok, uuid} = Ecto.UUID.dump(target.epoch)

    case Release.with_repo(GoodBase.Repo, fn -> GoodBase.Repo.query!(sql, [uuid], log: false) end) do
      %{rows: [[0, _]]} ->
        "no minutes recorded yet"

      %{rows: [[count, first]]} ->
        since = Calendar.strftime(first, "%Y-%m-%d %H:%M UTC")
        "kept #{count} recorded minute#{if count > 1, do: "s"} since #{since}"
    end
  end

  defp install! do
    before =
      Release.with_repo(GoodBase.Repo, fn -> Host.installation(@plugin) end)

    {statuses, output} = capture(fn -> GoodBase.Release.sync_plugins!() end)

    case statuses do
      %{@plugin => :active} ->
        if before && before.status == :active,
          do: line("plugin installation", "#{@plugin} was already active"),
          else: line("plugin installation", "activated #{@plugin}")

      {:error, message} ->
        Mix.raise(
          "Plugin sync failed: #{message}\n#{output}Check the statuses above and " <>
            "docs/extensibility/plugin-activation.md, then run this command again."
        )

      statuses ->
        Mix.raise(
          "Plugin sync left #{@plugin} #{inspect(statuses[@plugin])}: #{inspect(statuses)}. " <>
            "See docs/extensibility/plugin-activation.md, then run this command again."
        )
    end
  end

  defp capture(fun) do
    {:ok, io} = StringIO.open("")
    leader = Process.group_leader()
    Process.group_leader(self(), io)

    result =
      try do
        fun.()
      rescue
        error -> {:error, Exception.message(error)}
      after
        Process.group_leader(self(), leader)
      end

    {:ok, {_, output}} = StringIO.close(io)
    {result, output}
  end

  defp workloads do
    selector = Application.get_env(:goodbase, :workload_selector)

    if selector not in [nil, "", "all"] and
         not String.contains?(selector, "goodbase_observability") do
      line(
        "GOODBASE_WORKLOADS",
        "lacks goodbase_observability:retention, so no node here removes old minutes"
      )
    end
  end
end
