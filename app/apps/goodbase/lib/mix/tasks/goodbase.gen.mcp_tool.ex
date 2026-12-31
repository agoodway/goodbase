defmodule Mix.Tasks.Goodbase.Gen.McpTool do
  @shortdoc "Generates a GoodBase.MCP.Tools component module and HTTP test in a user app"

  @moduledoc """
  Generates a `GoodBase.MCP.Tools` component module (optionally with a linked
  `ui://` MCP Apps view) and a `GoodBaseWeb.MCPCase` test in a user app under
  `apps/`.

  ## Usage

      mix goodbase.gen.mcp_tool list_widgets --app my_app
      mix goodbase.gen.mcp_tool create_widget --app my_app --scope write --permission widgets:manage
      mix goodbase.gen.mcp_tool show_widget --app my_app --module MyApp.MCP.WidgetTools --view ui://widgets/card.html
      mix goodbase.gen.mcp_tool show_board --app notebook --view ui://notes/board-v1.html --interactive

  ## Options

    * `--app` - target user OTP app under `apps/<app>`. Required when run from
      the umbrella root; inferred when run inside a user app directory.
      Upstream apps are rejected.
    * `--module` - PascalCase module name for the generated `GoodBase.MCP.Tools`
      component. Defaults to `<AppModule>.MCP.<ToolModule>Tools`.
    * `--scope` - OAuth scope required by the tool: `read` (default) or `write`.
    * `--permission` - account permission name from `GoodBase.Authorization`
      (for example `widgets:view`), or omitted / `none` for `nil` (any member
      with `mcp:connect`).
    * `--description` - human-readable description shown to MCP clients.
    * `--view` - optional `ui://...` MCP Apps view URI to scaffold alongside
      the tool, linked via `_meta.ui.resourceUri` and served with
      `GoodBase.MCP.Result.view/3`.
    * `--interactive` - generate a standalone board in `clients/mcp-apps/<app>/<tool>/`
      instead of static HTML. Requires `--view` and read scope because refresh
      calls the same tool. Build with Bun before running the generated test
      or packaging the app. The task prints the commands and registration.
    * `--force` - overwrite existing files without prompting. Interactive
      generation only replaces files generated for this tool.
  """

  use Mix.Task

  alias Arbor.MCP.Apps
  alias GoodBase.MCP
  alias Mix.Generator
  alias Mix.Tasks.Goodbase.Mcp.CheckAssets

  require EEx

  @templates Path.expand("../../../priv/templates/mcp_apps/elixir", __DIR__)
  EEx.function_from_file(:defp, :interactive_tool, "#{@templates}/tool.ex.eex", [:opts])
  EEx.function_from_file(:defp, :interactive_test, "#{@templates}/tool_test.exs.eex", [:opts])

  @tool_regex ~r/\A[a-z][a-z0-9_]*\z/
  @atom_regex ~r/\A[a-z][a-z0-9_]*\z/
  @module_regex ~r/\A[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*\z/
  @permission_regex ~r/\A[a-z][a-z0-9_]*:[a-z][a-z0-9_]*\z/

  defp upstream_apps do
    Application.get_env(:goodbase, :upstream_apps, [:goodbase, :goodbase_web])
    |> Enum.map(&Atom.to_string/1)
  end

  @switches [
    app: :string,
    module: :string,
    scope: :string,
    permission: :string,
    description: :string,
    view: :string,
    interactive: :boolean,
    force: :boolean
  ]

  @impl Mix.Task
  @doc "Runs the generator with CLI `args`."
  @spec run([String.t()]) :: :ok
  def run(args), do: args |> parse_args!() |> generate()

  defp generate(%{interactive: false} = opts) do
    app_dir = resolve_app_dir!(opts.app)
    rel_path = Macro.underscore(opts.module)
    tool_path = Path.join([app_dir, "lib", "#{rel_path}.ex"])
    test_path = Path.join([app_dir, "test", "#{rel_path}_test.exs"])
    create_opts = [force: opts.force]

    Generator.create_file(tool_path, format_source(tool_source(opts)), create_opts)
    Generator.create_file(test_path, format_source(test_source(opts)), create_opts)
    print_next_steps(opts)
    :ok
  end

  defp generate(%{interactive: true} = opts) do
    if is_nil(opts.view), do: Mix.raise("--interactive requires --view ui://...")
    if opts.scope != :read, do: Mix.raise("--interactive requires --scope read for refresh")

    app_dir = resolve_app_dir!(opts.app)
    rel_path = Macro.underscore(opts.module)
    client = Path.join(["clients/mcp-apps", opts.app, opts.tool])
    client_dir = Path.expand("../../../#{client}", app_dir)
    tool_path = Path.join(app_dir, "lib/#{rel_path}.ex")
    test_path = "test/#{rel_path}_test.exs"

    sources = [
      {tool_path, format_source(interactive_tool(opts))},
      {Path.join(app_dir, test_path), format_source(interactive_test(opts))}
    ]

    browser = browser_files(client_dir, opts)
    files = sources ++ browser
    Enum.each(files, fn {path, _} -> check_target!(Path.expand(path), opts.force) end)
    if opts.force, do: check_ownership!(sources, browser, opts)

    owner = if opts.force and File.exists?(tool_path), do: opts.module
    asset = Path.expand("priv/mcp_apps/#{opts.tool}.html", app_dir)
    check_catalog!(opts, owner, asset)
    check_modules!(app_dir, opts.module, sources)
    check_target!(asset, owner != nil and File.exists?(Path.join(client_dir, "view.json")))
    check_other_manifests!(opts, client_dir)

    write_interactive!(files, opts.force)
    print_interactive_steps(opts, client, test_path)
    :ok
  end

  # Unwind in reverse order on failure. A sibling backup can be renamed back
  # without rewriting the original contents on a full disk.
  defp write_interactive!([], _force), do: :ok

  defp write_interactive!([{path, contents} | rest], force) do
    dir = Path.dirname(path)
    missing = Stream.iterate(dir, &Path.dirname/1) |> Enum.take_while(&(!File.dir?(&1)))
    backup = if force and File.exists?(path), do: backup!(path)

    try do
      Generator.create_file(path, contents, force: force)
      write_interactive!(rest, force)
    rescue
      error ->
        if backup, do: File.rename!(backup, path), else: File.rm(path)
        Enum.each(missing, &File.rmdir/1)
        reraise error, __STACKTRACE__
    else
      :ok ->
        if backup, do: File.rm(backup)
        :ok
    end
  end

  defp backup!(path) do
    copy = Path.join(Path.dirname(path), ".mcp-#{Ecto.UUID.generate()}")

    case File.cp(path, copy) do
      :ok ->
        copy

      {:error, reason} ->
        File.rm(copy)
        raise File.Error, reason: reason, action: "back up", path: path
    end
  end

  defp check_catalog!(opts, owner, asset) do
    # A freshly scaffolded product can configure a server that has no BEAM yet.
    Mix.Task.run("app.config")

    # Mix omits sibling apps outside the product's dependency tree from its code path.
    unless Mix.Project.umbrella?() do
      lib = Path.join(Mix.Project.build_path(), "lib")
      apps = Application.fetch_env!(:goodbase, :active_apps)
      Code.append_paths(Enum.map(apps, &Path.join([lib, Atom.to_string(&1), "ebin"])))
    end

    for module <- [MCP.server() | MCP.components()],
        entry <- declarations!(module),
        entry.id in [opts.tool, opts.view],
        inspect(entry.module) != owner do
      kind = if entry.id == opts.tool, do: "tool", else: "view"
      Mix.raise("#{kind} #{entry.id} already exists on #{inspect(entry.module)}")
    end

    # Account and admin catalogs are separate, but Bun writes to the same OTP priv directory.
    for {{app, tool}, module} <- CheckAssets.declared_assets(),
        Atom.to_string(app) == opts.app and tool == opts.tool,
        inspect(module) != owner do
      Mix.raise("cannot generate #{asset}: already declared by #{inspect(module)}")
    end
  end

  defp check_modules!(app_dir, name, [{tool, _}, {test, _}]) do
    targets = %{name => Path.expand(tool), "#{name}Test" => Path.expand(test)}

    for {alias_name, path} <- targets,
        module = Module.concat([alias_name]),
        Code.ensure_loaded?(module),
        source = module.module_info(:compile)[:source] || "unknown source",
        Path.expand(source) != path do
      Mix.raise("module #{alias_name} already exists in #{source}")
    end

    # Mix does not compile test scripts or every sibling product during generation.
    for app <- Path.wildcard(Path.expand("../*", app_dir)),
        Path.basename(app) not in upstream_apps(),
        path <- Path.wildcard(Path.join(app, "{lib,test}/**/*.{ex,exs}")),
        File.regular?(path),
        module <- source_modules(path, name),
        target = targets[module],
        target != path do
      Mix.raise("module #{module} already exists in #{path}")
    end
  end

  defp source_modules(path, name) do
    source = File.read!(path)

    with true <- String.contains?(source, name),
         {:ok, ast} <- Code.string_to_quoted(source, emit_warnings: false) do
      for {:defmodule, _, [module, _]} <- Macro.prewalker(ast), do: Macro.to_string(module)
    else
      _ -> []
    end
  end

  defp check_other_manifests!(%{tool: tool, view: uri}, client_dir) do
    root = Path.expand("../..", client_dir)

    for path <- Path.wildcard(Path.join(root, "*/*/view.json")),
        Path.dirname(path) != client_dir,
        File.regular?(path) do
      case Jason.decode(File.read!(path)) do
        {:ok, %{"tool" => ^tool}} -> Mix.raise("tool #{tool} already exists in #{path}")
        {:ok, %{"uri" => ^uri}} -> Mix.raise("view #{uri} already exists in #{path}")
        _ -> :ok
      end
    end
  end

  defp declarations!(module) do
    unless Code.ensure_loaded?(module) and function_exported?(module, :__mcp_dsl_component__, 0) do
      Mix.raise(
        "cannot check MCP declarations for #{inspect(module)}; compile the umbrella first"
      )
    end

    info = module.__mcp_dsl_component__()
    info.tools ++ info.resources
  end

  defp format_source(source) do
    [Code.format_string!(source, locals_without_parens: [access: 2]), "\n"]
    |> IO.iodata_to_binary()
  end

  defp browser_files(dir, opts) do
    templates = Application.app_dir(:goodbase, "priv/templates/mcp_apps")
    manifest = Jason.encode!(%{app: opts.app, tool: opts.tool, uri: opts.view}) <> "\n"

    required =
      ~w(package.json bun.lock tsconfig.json build.ts src/entry.ts src/main.ts preview/index.ts)

    source_files =
      templates
      |> Path.join("{src,preview}/**/*")
      |> Path.wildcard()
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, templates))

    files =
      for path <- Enum.uniq(required ++ source_files) do
        {Path.join(dir, path), File.read!(Path.join(templates, path))}
      end

    [{Path.join(dir, "view.json"), manifest} | files]
  end

  defp check_target!(path, force) do
    check_directory!(Path.dirname(path))

    case File.lstat(path) do
      {:error, :enoent} -> :ok
      {:ok, %{type: :regular, links: 1}} when force -> :ok
      _ -> Mix.raise("cannot generate #{path}: path already exists or is inaccessible")
    end
  end

  defp check_directory!(dir) do
    parent = Path.dirname(dir)
    if parent != dir, do: check_directory!(parent)

    case File.lstat(dir) do
      {:error, :enoent} -> :ok
      {:ok, %{type: :directory}} -> :ok
      _ -> Mix.raise("cannot generate under #{dir}: expected a directory, not a file or link")
    end
  end

  defp check_ownership!(sources, [{manifest, _} | _] = browser, opts) do
    marker = "# Generated by mix goodbase.gen.mcp_tool #{opts.tool}\n"

    for {path, _} <- sources, File.exists?(path) do
      unless String.starts_with?(File.read!(path), marker) do
        Mix.raise("refusing to overwrite #{path}: not generated for #{opts.tool}")
      end
    end

    if Enum.any?(browser, fn {path, _} -> File.exists?(path) end) do
      with {:ok, data} <- File.read(manifest),
           {:ok, %{"app" => app, "tool" => tool}} when app == opts.app and tool == opts.tool <-
             Jason.decode(data) do
        :ok
      else
        _ -> Mix.raise("refusing to overwrite browser files without a matching #{manifest}")
      end
    end
  end

  defp print_interactive_steps(opts, client, test_path) do
    Mix.shell().info("""

    Register the component in app/config/user_app.exs. MCPCase installs its own test server:

        if config_env() != :test do
          config :goodbase, :extra_mcp_components, "#{opts.app}.#{opts.tool}": #{opts.module}
        end

    From the repository root, build before running the HTTP test:

        (cd #{client} && bun install --frozen-lockfile && bun run build && bun run typecheck && bun test)
        (cd app && mix test apps/#{opts.app}/#{test_path})
        (cd #{client} && bun run preview)
    """)
  end

  defp parse_args!(args) do
    {parsed, positional, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      bad = Enum.map_join(invalid, ", ", fn {opt, _} -> opt end)
      Mix.raise("unknown option(s): #{bad}")
    end

    tool = parse_tool!(positional)
    app = parse_app!(parsed[:app])
    module = parse_module!(parsed[:module], app, tool)
    scope = parse_scope!(parsed[:scope])
    permission = parse_permission!(parsed[:permission])
    view = parse_view!(parsed[:view])
    description = parsed[:description] || default_description(tool)

    %{
      tool: tool,
      app: app,
      module: module,
      scope: scope,
      permission: permission,
      description: description,
      view: view,
      interactive: Keyword.get(parsed, :interactive, false),
      force: Keyword.get(parsed, :force, false)
    }
  end

  defp parse_tool!([tool]) do
    unless Regex.match?(@tool_regex, tool) do
      Mix.raise("invalid tool name #{inspect(tool)}: expected snake_case like list_widgets")
    end

    tool
  end

  defp parse_tool!(_other) do
    Mix.raise(
      "expected a single tool name, for example: mix goodbase.gen.mcp_tool list_widgets --app my_app"
    )
  end

  defp parse_app!(nil) do
    case Mix.Project.config()[:app] do
      nil ->
        Mix.raise("missing --app option (pass --app my_app to target apps/my_app)")

      app ->
        app |> Atom.to_string() |> validate_app!()
    end
  end

  defp parse_app!(app), do: validate_app!(app)

  defp validate_app!(app) do
    if app in upstream_apps() do
      Mix.raise(
        "refusing to generate into upstream app #{inspect(app)}; pass your user app with --app <my_app>"
      )
    end

    unless Regex.match?(@atom_regex, app) do
      Mix.raise("invalid --app #{inspect(app)}: expected lowercase letters, digits, and _")
    end

    app
  end

  defp parse_module!(nil, app, tool) do
    "#{Macro.camelize(app)}.MCP.#{Macro.camelize(tool)}Tools"
  end

  defp parse_module!(module, _app, _tool) do
    unless Regex.match?(@module_regex, module) do
      Mix.raise(
        "invalid --module #{inspect(module)}: expected a PascalCase module like MyApp.MCP.WidgetTools"
      )
    end

    module
  end

  defp parse_scope!(nil), do: :read
  defp parse_scope!("read"), do: :read
  defp parse_scope!("write"), do: :write

  defp parse_scope!(other) do
    Mix.raise("invalid --scope #{inspect(other)}: expected read or write")
  end

  defp parse_permission!(nil), do: nil
  defp parse_permission!("none"), do: nil

  defp parse_permission!(permission) do
    unless Regex.match?(@permission_regex, permission) do
      Mix.raise(
        ~s|invalid --permission #{inspect(permission)}: expected "feature:action" (for example "widgets:view")|
      )
    end

    permission
  end

  defp parse_view!(nil), do: nil

  defp parse_view!(uri) do
    unless match?({:ok, _}, Apps.resource(%{"uri" => uri, "name" => uri})) do
      Mix.raise(
        "invalid --view #{inspect(uri)}: expected a ui:// URI like ui://widgets/card.html"
      )
    end

    uri
  end

  defp default_description(tool) do
    tool |> String.replace("_", " ") |> String.capitalize()
  end

  defp resolve_app_dir!(app) do
    umbrella_candidate = Path.join(["apps", app])

    cwd_matches_app? =
      String.ends_with?(File.cwd!(), "/#{umbrella_candidate}") and File.exists?("mix.exs")

    cond do
      File.dir?(umbrella_candidate) ->
        umbrella_candidate

      cwd_matches_app? ->
        "."

      true ->
        Mix.raise("user app directory #{umbrella_candidate} does not exist")
    end
  end

  defp tool_source(%{view: nil} = opts) do
    """
    defmodule #{opts.module} do
      @moduledoc \"\"\"
      MCP tools for `#{opts.tool}`.
      \"\"\"

      use GoodBase.MCP.Tools

      alias GoodBase.MCP.Context
      alias GoodBase.MCP.Result, as: MCPResult

      access "#{opts.tool}", scope: :#{opts.scope}, permission: #{inspect(opts.permission)}

      tool "#{opts.tool}", #{inspect(opts.description)} do
        run fn _args, state ->
          scope = Context.current().scope

          {:ok, MCPResult.ok(%{account_slug: scope.account.slug, tool: "#{opts.tool}"}), state}
        end
      end
    end
    """
  end

  defp tool_source(%{view: view_uri} = opts) do
    """
    defmodule #{opts.module} do
      @moduledoc \"\"\"
      MCP tool `#{opts.tool}` and its linked MCP Apps view `#{view_uri}`.
      \"\"\"

      use GoodBase.MCP.Tools

      alias GoodBase.MCP.Context
      alias GoodBase.MCP.Result, as: MCPResult

      @view_html \"\"\"
      <!doctype html>
      <html>
        <head><meta charset="utf-8"><title>#{opts.description}</title></head>
        <body><h1>#{opts.description}</h1></body>
      </html>
      \"\"\"

      access "#{opts.tool}", scope: :#{opts.scope}, permission: #{inspect(opts.permission)}

      tool "#{opts.tool}", #{inspect(opts.description)} do
        meta %{"ui" => %{"resourceUri" => "#{view_uri}"}}

        run fn _args, state ->
          scope = Context.current().scope

          {:ok,
           MCPResult.ok(
             %{account_slug: scope.account.slug, tool: "#{opts.tool}"},
             %{"account" => scope.account.slug}
           ), state}
        end
      end

      access "#{view_uri}", scope: :read, permission: #{inspect(opts.permission)}

      resource "#{view_uri}", "#{opts.description} view" do
        mime_type "text/html;profile=mcp-app"

        read fn %{uri: uri}, state ->
          {:ok, MCPResult.view(uri, @view_html), state}
        end
      end
    end
    """
  end

  defp test_source(opts) do
    view_test =
      if opts.view do
        """

          test "reads the linked MCP Apps view", %{mcp: mcp} do
            assert %{"result" => %{"contents" => [%{"uri" => "#{opts.view}", "text" => html}]}} =
                     build_conn()
                     |> post_mcp(mcp.account, mcp.token, request(2, "resources/read", %{"uri" => "#{opts.view}"}))
                     |> json_response(200)

            assert html =~ "<title>#{opts.description}</title>"
          end
        """
      else
        ""
      end

    """
    defmodule #{opts.module}Test do
      use GoodBaseWeb.MCPCase, async: false

      setup :setup_mcp_account

      setup do
        GoodBase.MCPEnv.put_mcp_servers(
          server: GoodBase.MCP.DefaultServer,
          components: [#{opts.module}]
        )
      end

      test "calls #{opts.tool}", %{mcp: mcp} do
        assert %{"account_slug" => slug, "tool" => "#{opts.tool}"} = call_tool(mcp, "#{opts.tool}")
        assert slug == mcp.account.slug
      end#{view_test}
    end
    """
  end

  defp print_next_steps(opts) do
    Mix.shell().info("""

    Next steps:

    1. Register #{opts.module} in config/user_app.exs:

        config :goodbase, GoodBase.MCP, components: [#{opts.module}]

       (or add #{opts.module} to your GoodBase.MCP.Server's `components:` list).
    """)
  end
end
