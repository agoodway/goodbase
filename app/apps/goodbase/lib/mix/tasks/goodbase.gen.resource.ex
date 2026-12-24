defmodule Mix.Tasks.Goodbase.Gen.Resource do
  @shortdoc "Generates an account-scoped resource (table, context, page, tests) in a user app"

  @moduledoc """
  Generates a record type that belongs to an account, with a dashboard page to
  list, create, edit and delete it, in a user app under `apps/<app>`.

  Run from the umbrella root (`app/`).

  ## Usage

      mix goodbase.gen.resource Request title:string --app my_app
      mix goodbase.gen.resource Request title:string body:text due_on:date --app my_app --api --mcp

  The first argument is the singular schema name in PascalCase. Each field is
  `name:type`, where type is one of `string`, `text`, `integer`, `float`,
  `decimal`, `boolean`, `date` or `utc_datetime`. Every field is required.

  It writes, for `Request` in `my_app`:

    * a migration that creates the `requests` table with an `account_id`
      column, and grants the new permissions to the Admin and Member roles of
      accounts that already exist;
    * `MyApp.Requests`, a context whose every query is scoped to the caller's
      account and whose writes run in `GoodBase.Authorization.permission_transaction/3`,
      and the `MyApp.Requests.Request` schema;
    * `MyApp.Requests.Permissions` with `requests:view` and `requests:manage`;
    * `MyAppWeb.RequestsLive`, the dashboard page;
    * tests for the context and the page, including one showing that another
      account cannot see or change the record.

  ## Options

    * `--app` - the user app under `apps/<app>` (required). Upstream apps are
      rejected.
    * `--api` - also generate a JSON API controller under `/api/v1/<plural>`,
      its OpenAPI schemas and a test. Creates `<App>Web.ApiRouter` when the
      app has none.
    * `--mcp` - also generate MCP tools (`list_<plural>`, `get_<singular>`,
      `create_<singular>`, `update_<singular>`, `delete_<singular>`) and a test.
    * `--plural` - the snake_case plural, for names English rules get wrong
      (defaults to `requests` for `Request`, `categories` for `Category`).
    * `--table` - the table name (defaults to the plural).
    * `--force` - overwrite files this task generated before.

  The task only creates files. It prints the routes to add to your routers and
  the config to add; it never edits them. Navigation, the permission feature
  and the API router go in `config/user_app.runtime.exs`, which Goodbase reads
  at runtime, so editing them does not recompile the upstream apps. Register
  the one-time post-deploy grants and any MCP components in `config/user_app.exs`
  so the build can discover them without runtime config.
  """

  use Mix.Task

  @requirements ["app.config"]

  alias GoodBase.Authorization.Catalog
  alias Mix.Generator
  alias Mix.Tasks.Format

  require EEx

  @templates Path.expand("../../../priv/templates/gen_resource", __DIR__)

  for {name, file} <- [
        migration: "migration.exs",
        grants: "grants.ex",
        schema: "schema.ex",
        context: "context.ex",
        permissions: "permissions.ex",
        live: "live.ex",
        context_test: "context_test.exs",
        live_test: "live_test.exs",
        controller: "controller.ex",
        api_schemas: "api_schemas.ex",
        api_router: "api_router.ex",
        controller_test: "controller_test.exs",
        mcp_tools: "mcp_tools.ex",
        mcp_test: "mcp_test.exs"
      ] do
    EEx.function_from_file(:defp, name, Path.join(@templates, file <> ".eex"), [:r])
  end

  @switches [
    app: :string,
    api: :boolean,
    mcp: :boolean,
    plural: :string,
    table: :string,
    force: :boolean
  ]

  @snake ~r/\A[a-z][a-z0-9]*(_[a-z0-9]+)*\z/
  @schema_regex ~r/\A[A-Z][a-z0-9]*([A-Z][a-z0-9]*)*\z/
  @reserved ~w(id account account_id inserted_at updated_at)

  @types %{
    "string" => %{
      ecto: ":string",
      column: ":string",
      openapi: "type: :string, maxLength: 255",
      mcp: ":string",
      input: ~s(type="text"),
      samples: {~s("Sample 1"), ~s("Sample 2")}
    },
    "text" => %{
      ecto: ":string",
      column: ":text",
      openapi: "type: :string",
      mcp: ":string",
      input: ~s(type="textarea"),
      samples: {~s("Sample 1"), ~s("Sample 2")}
    },
    "integer" => %{
      ecto: ":integer",
      column: ":integer",
      openapi: "type: :integer, minimum: -2147483648, maximum: 2147483647",
      mcp: ":integer",
      input: ~s(type="number" min="-2147483648" max="2147483647"),
      samples: {"42", "43"}
    },
    "float" => %{
      ecto: ":float",
      column: ":float",
      openapi: "type: :number",
      mcp: ":number",
      input: ~s(type="number" step="any"),
      samples: {"1.5", "2.5"}
    },
    "decimal" => %{
      ecto: ":decimal",
      column: ":decimal",
      openapi: ~s(type: :string, format: :decimal, example: "12.5"),
      mcp: ":string",
      input: ~s(type="number" step="any"),
      samples: {~s("12.5"), ~s("13.5")}
    },
    "boolean" => %{
      ecto: ":boolean",
      column: ":boolean",
      openapi: "type: :boolean",
      mcp: ":boolean",
      input: ~s(type="checkbox"),
      samples: {"true", "false"}
    },
    "date" => %{
      ecto: ":date",
      column: ":date",
      openapi: "type: :string, format: :date",
      mcp: ":string",
      input: ~s(type="date"),
      samples: {~s("2026-01-15"), ~s("2026-02-16")}
    },
    "utc_datetime" => %{
      ecto: ":utc_datetime",
      column: ":utc_datetime",
      openapi: ~s(type: :string, format: :"date-time"),
      mcp: ":string",
      input: ~s(type="datetime-local" step="1"),
      samples: {~s("2026-01-15T10:30:47Z"), ~s("2026-02-16T11:45:13Z")}
    }
  }

  @impl Mix.Task
  @doc "Runs the generator with CLI `args`."
  @spec run([String.t()]) :: :ok
  def run(args) do
    r = parse_args!(args)
    app_dir = Path.join("apps", r.app)
    check_table!(r)
    check_feature!(r)

    migration = existing_or_new_migration(app_dir, r)

    api_router? =
      r.api? and not File.exists?(Path.join(app_dir, "lib/#{r.app}_web/api_router.ex"))

    files =
      files(r, api_router?) |> Enum.map(fn {path, fun} -> {Path.join(app_dir, path), fun} end)

    files = [{migration, &migration/1} | files]

    existing = for {path, _} <- files, File.exists?(path), do: path

    if existing != [] and not r.force do
      Mix.raise("""
      #{Enum.join(existing, ", ")} already exist; pass --force to overwrite them\
      """)
    end

    for {path, fun} <- files, do: Generator.create_file(path, format(path, fun.(r)), force: true)

    print_next_steps(r, api_router?)
    :ok
  end

  defp format(path, source) do
    {formatter, _opts} = Format.formatter_for_file(path)
    formatter.(source)
  end

  defp files(r, api_router?) do
    lib = "lib/#{r.app}"
    web = "lib/#{r.app}_web"

    base = [
      {"#{lib}/#{r.plural}.ex", &context/1},
      {"#{lib}/#{r.plural}/#{r.singular}.ex", &schema/1},
      {"#{lib}/#{r.plural}/permissions.ex", &permissions/1},
      {"#{lib}/#{r.plural}/grants.ex", &grants/1},
      {"#{web}/live/#{r.plural}_live.ex", &live/1},
      {"test/#{r.app}/#{r.plural}_test.exs", &context_test/1},
      {"test/#{r.app}_web/live/#{r.plural}_live_test.exs", &live_test/1}
    ]

    api =
      if r.api? do
        [
          {"#{web}/api/#{r.singular}_controller.ex", &controller/1},
          {"#{web}/schemas/#{r.singular}.ex", &api_schemas/1},
          {"test/#{r.app}_web/api/#{r.singular}_controller_test.exs", &controller_test/1}
        ] ++ if(api_router?, do: [{"#{web}/api_router.ex", &api_router/1}], else: [])
      else
        []
      end

    mcp =
      if r.mcp? do
        [
          {"#{lib}/mcp/#{r.singular}_tools.ex", &mcp_tools/1},
          {"test/#{r.app}/mcp/#{r.singular}_tools_test.exs", &mcp_test/1}
        ]
      else
        []
      end

    base ++ api ++ mcp
  end

  defp existing_or_new_migration(app_dir, r) do
    dir = Path.join(app_dir, "priv/repo/migrations")

    case Path.wildcard(Path.join(dir, "*_create_#{r.table}.exs")) do
      [path | _] ->
        path

      [] ->
        versions =
          Path.wildcard("{apps,deps}/*/priv/repo/migrations/*.exs")
          |> MapSet.new(&String.slice(Path.basename(&1), 0, 14))

        stamp =
          DateTime.utc_now(:second)
          |> Stream.iterate(&DateTime.add(&1, 1))
          |> Stream.map(&Calendar.strftime(&1, "%Y%m%d%H%M%S"))
          |> Enum.find(&(not MapSet.member?(versions, &1)))

        Path.join(dir, "#{stamp}_create_#{r.table}.exs")
    end
  end

  defp parse_args!(args) do
    {parsed, positional, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      Mix.raise("unknown option(s): #{Enum.map_join(invalid, ", ", &elem(&1, 0))}")
    end

    {schema, fields} = parse_positional!(positional)
    app = parse_app!(parsed[:app])
    singular = Macro.underscore(schema)
    plural = parse_snake!(parsed[:plural] || pluralize(singular), "--plural")
    table = parse_snake!(parsed[:table] || plural, "--table")
    if plural == singular, do: Mix.raise("--plural must differ from #{singular}")

    module = app_module(app)
    context = Macro.camelize(plural)

    %{
      app: app,
      module: module,
      web: "#{module}Web",
      context: "#{module}.#{context}",
      context_alias: context,
      schema: schema,
      schema_module: "#{module}.#{context}.#{schema}",
      singular: singular,
      plural: plural,
      table: table,
      slug: String.replace(plural, "_", "-"),
      human: humanize(singular),
      human_plural: humanize(plural),
      fields: fields,
      api?: Keyword.get(parsed, :api, false),
      mcp?: Keyword.get(parsed, :mcp, false),
      force: Keyword.get(parsed, :force, false)
    }
  end

  defp parse_positional!([schema | fields]) when fields != [] do
    unless Regex.match?(@schema_regex, schema) do
      Mix.raise(
        "invalid schema name #{inspect(schema)}: expected a singular PascalCase name like Request"
      )
    end

    fields = Enum.map(fields, &parse_field!/1)
    names = Enum.map(fields, & &1.name)
    if names != Enum.uniq(names), do: Mix.raise("each field name may appear only once")
    {schema, fields}
  end

  defp parse_positional!(_other) do
    Mix.raise(
      "expected a schema name and at least one field, for example: " <>
        "mix goodbase.gen.resource Request title:string --app my_app"
    )
  end

  defp parse_field!(arg) do
    with [name, type] <- String.split(arg, ":"),
         true <- Regex.match?(@snake, name),
         %{} = spec <- @types[type] do
      if name in @reserved, do: Mix.raise("field #{name} is generated for you; pick another name")

      spec
      |> Map.merge(%{name: name, type: type, label: humanize(name)})
      |> Map.merge(%{sample: elem(spec.samples, 0), sample2: elem(spec.samples, 1)})
    else
      _ ->
        Mix.raise(
          "invalid field #{inspect(arg)}: expected name:type with a snake_case name and a type in " <>
            Enum.join(Enum.sort(Map.keys(@types)), ", ")
        )
    end
  end

  defp parse_app!(nil),
    do: Mix.raise("missing --app option (pass --app my_app to target apps/my_app)")

  defp parse_app!(app) do
    upstream = Application.get_env(:goodbase, :upstream_apps, [:goodbase, :goodbase_web])

    cond do
      app in Enum.map(upstream, &Atom.to_string/1) or String.starts_with?(app, "goodbase") ->
        Mix.raise("refusing to generate into upstream app #{inspect(app)}; pass your user app")

      not Regex.match?(@snake, app) ->
        Mix.raise("invalid --app #{inspect(app)}: expected lowercase letters, digits, and _")

      not File.regular?(Path.join(["apps", app, "mix.exs"])) ->
        Mix.raise(
          "apps/#{app}/mix.exs does not exist; run from the umbrella root (app/) " <>
            "after mix goodbase.gen.app #{app}"
        )

      true ->
        app
    end
  end

  defp app_module(app) do
    source = File.read!(Path.join(["apps", app, "mix.exs"]))

    case Regex.run(~r/defmodule\s+([A-Z][\w.]*)\.MixProject\b/, source) do
      [_, module] -> module
      nil -> Macro.camelize(app)
    end
  end

  defp parse_snake!(value, option) do
    unless Regex.match?(@snake, value) do
      Mix.raise("invalid #{option} #{inspect(value)}: expected snake_case")
    end

    value
  end

  defp pluralize(word) do
    cond do
      String.ends_with?(word, ~w(s x z ch sh)) -> word <> "es"
      Regex.match?(~r/[^aeiou]y\z/, word) -> String.slice(word, 0..-2//1) <> "ies"
      true -> word <> "s"
    end
  end

  defp humanize(snake), do: snake |> String.replace("_", " ") |> String.capitalize()

  defp aliases(modules) do
    modules |> Enum.sort_by(&String.downcase/1) |> Enum.map_join("\n  ", &"alias #{&1}")
  end

  defp attrs(r, key), do: Enum.map_join(r.fields, ", ", &"#{&1.name}: #{Map.fetch!(&1, key)}")

  defp expected(%{type: "decimal"} = f, key), do: "Decimal.new(#{Map.fetch!(f, key)})"
  defp expected(%{type: "date"} = f, key), do: "Date.from_iso8601!(#{Map.fetch!(f, key)})"

  defp expected(%{type: "utc_datetime"} = f, key),
    do: "elem(DateTime.from_iso8601(#{Map.fetch!(f, key)}), 1)"

  defp expected(f, key), do: Map.fetch!(f, key)

  defp update_match(%{fields: [first | rest]}) do
    kept = for f <- Enum.take(rest, 1), do: ~s(, "#{f.name}" => #{f.sample})
    ~s("#{first.name}" => #{first.sample2}#{kept})
  end

  defp cell(r, %{type: "boolean", name: name}),
    do: ~s[{if #{r.singular}.#{name}, do: "Yes", else: "No"}]

  defp cell(r, %{type: "decimal", name: name}), do: "{Decimal.to_string(#{r.singular}.#{name})}"

  defp cell(r, %{type: "utc_datetime", name: name}),
    do: "{GoodBaseWeb.Format.timestamp(#{r.singular}.#{name})}"

  defp cell(r, %{name: name}), do: "{#{r.singular}.#{name}}"

  defp lossless_mcp_value(r, %{type: "date", name: name}),
    do: "Date.to_iso8601(#{r.singular}.#{name})"

  defp lossless_mcp_value(r, %{type: "decimal", name: name}),
    do: "Decimal.to_string(#{r.singular}.#{name})"

  defp lossless_mcp_value(r, %{name: name}), do: "#{r.singular}.#{name}"

  defp check_table!(r) do
    pattern = ~r/table\(\s*(:#{r.table}|"#{r.table}")\s*[,)]/

    own = Path.wildcard("apps/#{r.app}/priv/repo/migrations/*_create_#{r.table}.exs")

    taken =
      Path.wildcard("{apps,deps}/*/priv/repo/migrations/*.exs")
      |> Enum.reject(&(&1 in own))
      |> Enum.find(&Regex.match?(pattern, File.read!(&1)))

    if taken do
      Mix.raise("table #{r.table} is already used by #{taken}; pass --table to pick another name")
    end
  end

  defp check_feature!(r) do
    own = "#{r.context}.Permissions"

    if Enum.any?(Catalog.features(), &(inspect(&1) != own and &1.key() == r.plural)) do
      Mix.raise(
        "the permission feature #{inspect(r.plural)} already exists; pass --plural to pick another name"
      )
    end
  end

  defp print_next_steps(r, api_router?) do
    router = "apps/#{r.app}/lib/#{r.app}_web/api_router.ex"

    api_routes =
      ~w(get:index post:create get:show patch:update delete:delete)
      |> Enum.map_join("\n", fn verb_action ->
        [verb, action] = String.split(verb_action, ":")
        path = if action in ~w(index create), do: r.slug, else: "#{r.slug}/:id"
        ~s(        #{verb} "/#{path}", #{r.schema}Controller, :#{action})
      end)

    api_step =
      cond do
        not r.api? -> ""
        api_router? -> "\n   Created #{router} with the /api/v1/#{r.slug} routes.\n"
        true -> "\n   Add to the /api/v1 scope in #{router}:\n\n#{api_routes}\n"
      end

    Mix.shell().info("""

    Next steps:

    1. Add the page to account_scope in apps/#{r.app}/lib/#{r.app}_web/router.ex:

            live "/#{r.slug}", #{r.context_alias}Live, :index
    #{api_step}
    2. Add to config/user_app.runtime.exs, which Goodbase reads at runtime, so
       editing it does not recompile the upstream apps. Create the file with
       `import Config` as its first line if it does not exist. These keys merge
       with what is there:

    #{config_snippet(runtime_config(r, api_router?))}
    #{compile_step(r)}
    3. Migrate and run the tests:

            mix ecto.migrate
            mix test apps/#{r.app}/test
    """)
  end

  defp compile_step(r) do
    grants =
      ~s(config :goodbase, :extra_data_migrations, "#{r.app}.#{r.plural}": {"#{r.app}.#{r.plural}", #{r.context}.Grants})

    tools =
      if r.mcp?,
        do: [
          ~s(config :goodbase, :extra_mcp_components, "#{r.app}.#{r.plural}": #{r.module}.MCP.#{r.schema}Tools)
        ],
        else: []

    """

       Add to config/user_app.exs for the post-deploy permission backfill and any MCP tools:

    #{config_snippet([grants | tools])}
    """
  end

  defp runtime_config(r, api_router?) do
    nav = [
      label: r.human_plural,
      icon: "hero-rectangle-stack",
      path: "/dashboard/accounts/:account_slug/#{r.slug}",
      permission: "#{r.plural}:view"
    ]

    Enum.filter(
      [
        ~s(config :goodbase, :extra_permission_features, "#{r.app}.#{r.plural}": #{r.context}.Permissions),
        "config :goodbase_web, :dashboard_nav, account: [items: [#{r.plural}: #{inspect(nav)}]]",
        api_router? && "config :goodbase_web, :api_router, #{r.web}.ApiRouter"
      ],
      & &1
    )
  end

  defp config_snippet(entries) do
    entries
    |> Enum.map_join("\n\n", &IO.iodata_to_binary(Code.format_string!(&1)))
    |> String.replace(~r/^(?=.)/m, "    ")
  end
end
