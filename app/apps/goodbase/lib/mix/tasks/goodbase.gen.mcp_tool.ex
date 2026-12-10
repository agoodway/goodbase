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
    * `--force` - overwrite existing files without prompting.
  """

  use Mix.Task

  alias Mix.Generator

  @upstream_apps ~w(goodbase goodbase_web goodbase_routines goodbase_webhooks goodbase_issues goodbase_support goodbase_analytics goodbase_pgrest)
  @tool_regex ~r/\A[a-z][a-z0-9_]*\z/
  @atom_regex ~r/\A[a-z][a-z0-9_]*\z/
  @module_regex ~r/\A[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*\z/
  @permission_regex ~r/\A[a-z][a-z0-9_]*:[a-z][a-z0-9_]*\z/

  @switches [
    app: :string,
    module: :string,
    scope: :string,
    permission: :string,
    description: :string,
    view: :string,
    force: :boolean
  ]

  @impl Mix.Task
  @doc "Runs the generator with CLI `args`."
  @spec run([String.t()]) :: :ok
  def run(args) do
    opts = parse_args!(args)
    app_dir = resolve_app_dir!(opts.app)
    rel_path = Macro.underscore(opts.module)
    tool_path = Path.join([app_dir, "lib", "#{rel_path}.ex"])
    test_path = Path.join([app_dir, "test", "#{rel_path}_test.exs"])
    create_opts = [force: opts.force]

    Generator.create_file(tool_path, tool_source(opts), create_opts)
    Generator.create_file(test_path, test_source(opts), create_opts)
    print_next_steps(opts)
    :ok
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
    if app in @upstream_apps do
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
    unless String.starts_with?(uri, "ui://") and String.length(uri) > 5 do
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
    cwd_matches_app? = Path.basename(File.cwd!()) == app and File.exists?("mix.exs")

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
        GoodBase.MCPEnv.put_mcp_components([#{opts.module}])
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
