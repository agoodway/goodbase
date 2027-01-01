defmodule Mix.Tasks.Goodbase.Gen.App do
  @shortdoc "Generates a new product umbrella app and config/user_app.exs starter"

  @moduledoc """
  Generates a user app under `apps/<name>` wired into Goodbase's permissions,
  browser router, dashboard navigation, and (optionally) MCP server,
  plus `config/user_app.exs` and `config/user_app.runtime.exs`.

  The brand and dashboard navigation go in `config/user_app.runtime.exs`
  because Goodbase reads them only at runtime, so editing them does not
  recompile the upstream apps.

  Run from the `app/` umbrella root.

  ## Usage

      mix goodbase.gen.app my_app
      mix goodbase.gen.app my_app --mcp
      mix goodbase.gen.app my_app --mcp --brand "Widgetly"

  ## Options

    * `--module` - root PascalCase module name (defaults to `Macro.camelize(name)`).
    * `--brand` - brand display name in `config/user_app.runtime.exs` (defaults to the
      humanized app name).
    * `--mcp` - also generate `<Module>.MCP.Tools`, `<Module>.MCP.Server`, and
      an MCP HTTP test, and configure `GoodBase.MCP` to serve it.
    * `--force` - overwrite existing files (including both config files)
      without prompting. The task compiles the project first, so fix any
      compile error in the existing files before you use it.

  Active optional apps can add options through `GoodBase.AppGenerator`. Each one
  adds the app as an umbrella dependency and its config to `config/user_app.exs`.
  See `app/AGENTS.md` for the options and the apps they need.
  """

  use Mix.Task

  # Generators registered by optional apps must be loadable. Not "app.config":
  # it evaluates runtime.exs, which can require secrets.
  @requirements ["compile"]

  alias GoodBase.Extensions
  alias Mix.Generator

  @atom_regex ~r/\A[a-z][a-z0-9_]*\z/
  @module_regex ~r/\A[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*\z/

  defp upstream_apps do
    Application.get_env(:goodbase, :upstream_apps, [:goodbase, :goodbase_web])
    |> Enum.map(&Atom.to_string/1)
  end

  @switches [
    module: :string,
    brand: :string,
    mcp: :boolean,
    force: :boolean
  ]

  @impl Mix.Task
  @doc "Runs the generator with CLI `args`."
  @spec run([String.t()]) :: :ok
  def run(args) do
    opts = parse_args!(args)
    ensure_umbrella_root!()

    app_dir = Path.join("apps", opts.app)

    if File.dir?(app_dir) and not opts.force do
      Mix.raise("directory #{app_dir} already exists; pass --force to overwrite")
    end

    create_opts = [force: opts.force]
    files = base_files(opts) ++ mcp_files(opts)

    Enum.each(files, fn {rel_path, content} ->
      path = Path.join(app_dir, rel_path)
      Generator.create_file(path, format_source(content), create_opts)
    end)

    write_config(Path.join("config", "user_app.exs"), user_app_config(opts), opts, create_opts)

    write_config(
      Path.join("config", "user_app.runtime.exs"),
      user_app_runtime_config(opts),
      opts,
      create_opts
    )

    print_next_steps(opts)
    :ok
  end

  defp parse_args!(args) do
    generators = Extensions.entries(:extra_app_generators)
    switches = @switches ++ Enum.map(generators, &{&1.option(), :boolean})
    Extensions.unique!(Keyword.keys(switches), :"extra_app_generators option")

    {parsed, positional, invalid} = OptionParser.parse(args, strict: switches)

    if invalid != [] do
      bad = Enum.map_join(invalid, ", ", fn {opt, _} -> opt end)
      Mix.raise("unknown option(s): #{bad}")
    end

    app = parse_app!(positional)
    module = parse_module!(parsed[:module], app)
    brand = parsed[:brand] || humanize(app)
    slug = String.replace(app, "_", "-")

    %{
      app: app,
      slug: slug,
      module: module,
      web_module: "#{module}Web",
      brand: brand,
      mark: brand_mark(brand),
      mcp?: Keyword.get(parsed, :mcp, false),
      generators: Enum.filter(generators, &Keyword.get(parsed, &1.option(), false)),
      force: Keyword.get(parsed, :force, false)
    }
  end

  defp parse_app!([app]) do
    if app in upstream_apps() do
      Mix.raise("refusing to generate upstream app #{inspect(app)}; pick a product app name")
    end

    unless Regex.match?(@atom_regex, app) do
      Mix.raise("invalid app name #{inspect(app)}: expected lowercase letters, digits, and _")
    end

    app
  end

  defp parse_app!(_other) do
    Mix.raise("expected a single app name, for example: mix goodbase.gen.app my_app --mcp")
  end

  defp parse_module!(nil, app), do: Macro.camelize(app)

  defp parse_module!(module, _app) do
    unless Regex.match?(@module_regex, module) do
      Mix.raise("invalid --module #{inspect(module)}: expected a PascalCase module like MyApp")
    end

    module
  end

  defp ensure_umbrella_root! do
    unless File.dir?("apps") and File.dir?("config") do
      Mix.raise("run mix goodbase.gen.app from the umbrella root directory (app/)")
    end
  end

  defp humanize(app) do
    app
    |> String.split("_", trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp brand_mark(brand) do
    words =
      brand
      |> String.replace(~r/[^A-Za-z0-9\s]/, "")
      |> String.split(~r/\s+/, trim: true)

    case words do
      [first, second | _] ->
        String.upcase(String.first(first) <> String.first(second))

      [single] ->
        single |> String.slice(0, 2) |> String.upcase()

      [] ->
        "GB"
    end
  end

  defp base_files(opts) do
    [
      {"mix.exs", mix_exs(opts)},
      {".formatter.exs", formatter_exs()},
      {"lib/#{opts.app}.ex", root_module(opts)},
      {"lib/#{opts.app}/application.ex", application_module(opts)},
      {"lib/#{opts.app}/permissions.ex", permissions_module(opts)},
      {"lib/#{opts.app}_web/router.ex", router_module(opts)},
      {"lib/#{opts.app}_web/live/home_live.ex", home_live_module(opts)},
      {"priv/repo/migrations/.formatter.exs", migrations_formatter_exs()},
      {grant_migration_path(opts), grant_migration(opts)},
      {"test/test_helper.exs", test_helper()},
      {"test/#{opts.app}_web/live/home_live_test.exs", home_live_test(opts)}
    ]
  end

  defp mcp_files(%{mcp?: false}), do: []

  defp mcp_files(%{mcp?: true} = opts) do
    [
      {"lib/#{opts.app}/mcp/tools.ex", mcp_tools_module(opts)},
      {"lib/#{opts.app}/mcp/server.ex", mcp_server_module(opts)},
      {"test/#{opts.app}/mcp/tools_test.exs", mcp_tools_test(opts)}
    ]
  end

  # The new app's own .formatter.exs is not part of the running Mix project yet.
  defp format_source(content) do
    locals = [access: 2, live: 3, on_mount: 1]
    [Code.format_string!(content, locals_without_parens: locals), "\n"]
  end

  defp write_config(path, content, opts, create_opts) do
    if File.exists?(path) and not opts.force do
      Mix.shell().info("""

      Skipped #{path} because it already exists (pass --force to overwrite).
      Merge these settings into #{path}:

      #{content}
      """)
    else
      Generator.create_file(path, format_source(content), create_opts)
    end
  end

  defp format_generator_dep(generator) do
    case generator.dependency() do
      {app, dep_opts} when is_atom(app) and is_list(dep_opts) ->
        rendered = Enum.map_join(dep_opts, ", ", fn {k, v} -> "#{k}: #{inspect(v)}" end)
        "\n      {#{inspect(app)}, #{rendered}},"

      app when is_atom(app) ->
        "\n      {#{inspect(app)}, in_umbrella: true},"
    end
  end

  defp mix_exs(opts) do
    extra_deps = Enum.map_join(opts.generators, &format_generator_dep/1)

    """
    defmodule #{opts.module}.MixProject do
      use Mix.Project

      def project do
        [
          app: :#{opts.app},
          version: "0.1.0",
          build_path: "../../_build",
          config_path: "../../config/config.exs",
          deps_path: "../../deps",
          lockfile: "../../mix.lock",
          elixir: "~> 1.17",
          elixirc_paths: elixirc_paths(Mix.env()),
          start_permanent: Mix.env() == :prod,
          compilers: [:phoenix_live_view] ++ Mix.compilers(),
          listeners: [Phoenix.CodeReloader],
          aliases: aliases(),
          deps: deps()
        ]
      end

      def application do
        [
          mod: {#{opts.module}.Application, []},
          extra_applications: [:logger]
        ]
      end

      defp elixirc_paths(:test), do: ["lib", "test/support"]
      defp elixirc_paths(_), do: ["lib"]

      defp deps do
        [
          {:goodbase, in_umbrella: true},#{extra_deps}
          {:goodbase_web, in_umbrella: true}
        ]
      end

      defp aliases do
        [
          setup: ["deps.get", "ecto.migrate"],
          "ecto.migrate": ["goodbase.migrate"],
          test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
        ]
      end
    end
    """
  end

  defp formatter_exs do
    """
    [
      import_deps: [:ecto, :ecto_sql, :phoenix, :goodbase],
      subdirectories: ["priv/*/migrations"],
      inputs: ["*.{ex,exs}", "{config,lib,test}/**/*.{ex,exs}"]
    ]
    """
  end

  defp migrations_formatter_exs do
    """
    [
      import_deps: [:ecto_sql],
      inputs: ["*.exs"]
    ]
    """
  end

  defp root_module(opts) do
    """
    defmodule #{opts.module} do
      @moduledoc \"\"\"
      #{opts.brand} product contexts and domain logic.
      \"\"\"
    end
    """
  end

  defp application_module(opts) do
    """
    defmodule #{opts.module}.Application do
      @moduledoc false

      use Application

      @impl true
      def start(_type, _args) do
        children = []
        opts = [strategy: :one_for_one, name: #{opts.module}.Supervisor]
        Supervisor.start_link(children, opts)
      end
    end
    """
  end

  defp permissions_module(opts) do
    """
    defmodule #{opts.module}.Permissions do
      @moduledoc \"\"\"
      Account permissions for #{opts.brand}.
      \"\"\"

      @behaviour GoodBase.Authorization.Feature

      alias GoodBase.Authorization.Permission

      @impl true
      def key, do: "#{opts.app}"

      @impl true
      def name, do: "#{opts.brand}"

      @impl true
      def permissions do
        [
          %Permission{
            name: "#{opts.app}:view",
            description: "Access #{opts.brand}",
            default_roles: [:admin, :member]
          }
        ]
      end
    end
    """
  end

  # --force reuses the earlier migration instead of adding a second one.
  defp grant_migration_path(opts) do
    dir = "priv/repo/migrations"
    name = "grant_#{opts.app}_permissions.exs"

    case Path.wildcard(Path.join(["apps", opts.app, dir, "*_#{name}"])) do
      [path | _] ->
        Path.join(dir, Path.basename(path))

      [] ->
        stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")
        Path.join(dir, "#{stamp}_#{name}")
    end
  end

  defp grant_migration(opts) do
    """
    defmodule #{opts.module}.Repo.Migrations.Grant#{Macro.camelize(opts.app)}Permissions do
      @moduledoc \"\"\"
      Grants `#{opts.app}:view` to the Admin and Member roles of accounts that
      exist already. New accounts get it from `#{opts.module}.Permissions`.
      \"\"\"
      use Ecto.Migration

      alias GoodBase.Authorization

      def up do
        for role <- [:admin, :member] do
          :ok = Authorization.grant_to_template_roles(role, ["#{opts.app}:view"])
        end
      end

      def down, do: :ok
    end
    """
  end

  defp router_module(opts) do
    """
    defmodule #{opts.web_module}.Router do
      @moduledoc \"\"\"
      Browser routes for #{opts.brand}, mounted under `/dashboard` and `/admin`.
      \"\"\"

      use GoodBaseWeb.BrowserRouter

      account_scope #{opts.web_module} do
        live "/#{opts.slug}", HomeLive, :index
      end
    end
    """
  end

  defp home_live_module(opts) do
    """
    defmodule #{opts.web_module}.HomeLive do
      @moduledoc \"\"\"
      Starter account page for #{opts.brand}.
      \"\"\"

      use GoodBaseWeb, :live_view

      on_mount {GoodBaseWeb.UserAuth, {:require_permission, "#{opts.app}:view"}}

      @impl true
      def mount(_params, _session, socket) do
        {:ok,
         assign(socket,
           active_nav: :#{opts.app},
           page_title: "#{opts.brand}",
           breadcrumbs: [%{label: "#{opts.brand}"}]
         )}
      end

      @impl true
      def render(assigns) do
        ~H\"\"\"
        <div class="space-y-4">
          <h1 class="text-2xl font-semibold">#{opts.brand} for {@current_account.name}</h1>
          <p class="text-sm opacity-75">
            Edit <code>apps/#{opts.app}/lib/#{opts.app}_web/live/home_live.ex</code> to build your workspace.
          </p>
        </div>
        \"\"\"
      end
    end
    """
  end

  defp test_helper do
    """
    {:ok, _} = Application.ensure_all_started(:goodbase_web)
    ExUnit.start()
    GoodBase.FeatureTags.configure_exclusions()
    Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)
    """
  end

  defp home_live_test(opts) do
    """
    defmodule #{opts.web_module}.HomeLiveTest do
      use GoodBaseWeb.ConnCase, async: true

      import GoodBase.AccountsFixtures
      import Phoenix.LiveViewTest

      test "a member sees the #{opts.brand} page", %{conn: conn} do
        account = account_fixture()
        user = user_fixture()
        account_user_fixture(user, account, :member)

        {:ok, _view, html} =
          conn |> log_in_user(user) |> live("/dashboard/accounts/\#{account.slug}/#{opts.slug}")

        assert html =~ "#{opts.brand} for \#{account.name}"
      end
    end
    """
  end

  defp mcp_tools_module(opts) do
    """
    defmodule #{opts.module}.MCP.Tools do
      @moduledoc \"\"\"
      MCP tools for #{opts.brand}.
      \"\"\"

      use GoodBase.MCP.Tools

      alias GoodBase.MCP.Context
      alias GoodBase.MCP.Result, as: MCPResult

      access "#{opts.app}_status", scope: :read, permission: "#{opts.app}:view"

      tool "#{opts.app}_status", "Return status for the current account in #{opts.brand}" do
        run fn _args, state ->
          scope = Context.current().scope

          {:ok,
           MCPResult.ok(%{
             app: "#{opts.app}",
             account: %{id: scope.account.id, slug: scope.account.slug, name: scope.account.name}
           }), state}
        end
      end
    end
    """
  end

  defp mcp_server_module(opts) do
    """
    defmodule #{opts.module}.MCP.Server do
      @moduledoc \"\"\"
      MCP server for #{opts.brand}.
      \"\"\"

      use GoodBase.MCP.Server,
        name: "#{opts.slug}",
        version: "0.1.0",
        instructions: "Use #{opts.app}_status or whoami to inspect the connected account.",
        components: [#{opts.module}.MCP.Tools]
    end
    """
  end

  defp mcp_tools_test(opts) do
    """
    defmodule #{opts.module}.MCP.ToolsTest do
      use GoodBaseWeb.MCPCase, async: false

      setup :setup_mcp_account

      setup do
        GoodBase.MCPEnv.put_mcp_server(#{opts.module}.MCP.Server)
      end

      test "#{opts.app}_status returns the current account", %{mcp: mcp} do
        assert %{"app" => "#{opts.app}", "account" => %{"slug" => slug}} =
                 call_tool(mcp, "#{opts.app}_status")

        assert slug == mcp.account.slug
      end
    end
    """
  end

  defp user_app_config(opts) do
    mcp_block =
      if opts.mcp? do
        """

        config :goodbase, GoodBase.MCP, server: #{opts.module}.MCP.Server
        """
      else
        ""
      end

    extra_config = Enum.map_join(opts.generators, &"\n#{&1.config()}")

    """
    import Config

    config :#{opts.app}, ecto_repos: [GoodBase.Repo]

    config :goodbase_web, :browser_router, #{opts.web_module}.Router
    config :goodbase, GoodBase.Authorization, features: [#{opts.module}.Permissions]#{mcp_block}#{extra_config}
    """
  end

  # Settings Goodbase reads only at runtime. Editing them here leaves the
  # upstream apps compiled, while the same edit in user_app.exs recompiles them.
  defp user_app_runtime_config(opts) do
    """
    import Config

    config :goodbase_web, :brand, name: "#{opts.brand}", mark: "#{opts.mark}"

    # List the app's GoodBase.Features.Source modules here, such as
    # `#{opts.app}: [#{opts.module}.Features.Orders]`. Each declares units and their
    # outcomes. Tag the tests that prove each outcome, call run_unit in them,
    # then check with `mix goodbase.units`.
    config :goodbase, :extra_feature_sources, #{opts.app}: []

    config :goodbase_web, :dashboard_nav,
      account: [
        items: [
          #{opts.app}: [
            label: "#{opts.brand}",
            icon: "hero-cube",
            path: "/dashboard/accounts/:account_slug/#{opts.slug}",
            permission: "#{opts.app}:view"
          ]
        ]
      ]
    """
  end

  defp print_next_steps(opts) do
    Mix.shell().info("""

    Next steps:

    1. Give existing accounts the app's permission, then run its tests:

        mix ecto.migrate
        mix test apps/#{opts.app}/test

    2. Put environment-specific overrides in `config/user_app.<env>.exs`
       (for example `config/user_app.dev.exs` or `config/user_app.prod.exs`)
       and runtime settings, secrets and env vars in `config/user_app.runtime.exs`.

    3. Add more MCP tools to apps/#{opts.app} anytime with:

        mix goodbase.gen.mcp_tool list_items --app #{opts.app}

    4. Declare what the app does as units in a GoodBase.Features.Source, list
       it under :extra_feature_sources in config/user_app.runtime.exs, tag the
       tests that prove each outcome, and run `mix goodbase.units` after `mix test`.
    """)
  end
end
