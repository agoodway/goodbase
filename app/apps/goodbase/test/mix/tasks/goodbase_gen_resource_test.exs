defmodule Mix.Tasks.Goodbase.Gen.ResourceTest do
  use ExUnit.Case, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias Ecto.Migration.Runner
  alias GoodBase.Authorization.Catalog
  alias GoodBase.Repo
  alias GoodBase.TestEnv
  alias Mix.Tasks.Goodbase.Gen.Resource

  @fields ~w(name:string notes:text quantity:integer cost:decimal weight:float active:boolean
             due_on:date checked_at:utc_datetime)

  setup do
    original_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    TestEnv.put_env_on_exit(:goodbase, :extra_permission_features, [])

    unique = System.unique_integer([:positive])
    tmp_dir = Path.join(System.tmp_dir!(), "goodbase resource gen #{unique}")
    app = "res_app_#{unique}"
    File.mkdir_p!(Path.join(tmp_dir, "apps/#{app}"))
    File.write!(Path.join(tmp_dir, "apps/#{app}/mix.exs"), "")

    on_exit(fn ->
      Mix.shell(original_shell)
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir, app: app, module: Macro.camelize(app)}
  end

  defp run_in(tmp_dir, args), do: File.cd!(tmp_dir, fn -> Resource.run(args) end)

  defp next_steps do
    assert_received {:mix_shell, :info, ["\nNext steps:" <> _ = message]}
    message
  end

  defp generated(tmp_dir, app) do
    root = Path.join(tmp_dir, "apps/#{app}")

    root
    |> Path.join("**/*.{ex,exs}")
    |> Path.wildcard()
    |> Enum.reject(&(&1 == Path.join(root, "mix.exs")))
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.map(&String.replace(&1, ~r/\d{14}_/, "<ts>_"))
    |> Enum.sort()
  end

  test "writes the base files, the API and MCP files only with their flags, and parseable code",
       %{tmp_dir: tmp_dir, app: app, module: module} do
    assert :ok = run_in(tmp_dir, ["Request" | @fields] ++ ["--app", app])

    assert generated(tmp_dir, app) == [
             "lib/#{app}/requests.ex",
             "lib/#{app}/requests/grants.ex",
             "lib/#{app}/requests/permissions.ex",
             "lib/#{app}/requests/request.ex",
             "lib/#{app}_web/live/requests_live.ex",
             "priv/repo/migrations/<ts>_create_requests.exs",
             "test/#{app}/requests_test.exs",
             "test/#{app}_web/live/requests_live_test.exs"
           ]

    steps = next_steps()
    assert steps =~ ~s(live "/requests", RequestsLive, :index)
    refute steps =~ "api_router"
    refute steps =~ "extra_mcp_components"

    before = generated(tmp_dir, app)
    assert :ok = run_in(tmp_dir, ["Category", "name:string", "--app", app, "--api", "--mcp"])

    assert generated(tmp_dir, app) -- before == [
             "lib/#{app}/categories.ex",
             "lib/#{app}/categories/category.ex",
             "lib/#{app}/categories/grants.ex",
             "lib/#{app}/categories/permissions.ex",
             "lib/#{app}/mcp/category_tools.ex",
             "lib/#{app}_web/api/category_controller.ex",
             "lib/#{app}_web/api_router.ex",
             "lib/#{app}_web/live/categories_live.ex",
             "lib/#{app}_web/schemas/category.ex",
             "priv/repo/migrations/<ts>_create_categories.exs",
             "test/#{app}/categories_test.exs",
             "test/#{app}/mcp/category_tools_test.exs",
             "test/#{app}_web/api/category_controller_test.exs",
             "test/#{app}_web/live/categories_live_test.exs"
           ]

    controller =
      File.read!(Path.join(tmp_dir, "apps/#{app}/lib/#{app}_web/api/category_controller.ex"))

    for action <- ~w(index show create update delete) do
      assert controller =~ ~r/@doc ".+"\n  def #{action}\(/
    end

    {runtime, compile} = config_blocks(next_steps())
    Code.string_to_quoted!(runtime)
    assert runtime =~ ~s("#{app}.categories": #{module}.Categories.Permissions)
    assert runtime =~ "config :goodbase_web, :api_router, #{module}Web.ApiRouter"
    assert runtime =~ ~s(path: "/dashboard/accounts/:account_slug/categories")
    refute runtime =~ "extra_mcp_components"

    versions =
      Path.wildcard(Path.join(tmp_dir, "apps/*/priv/repo/migrations/*.exs"))
      |> Enum.map(&String.slice(Path.basename(&1), 0, 14))

    assert length(Enum.uniq(versions)) == 2

    config = Config.Reader.eval!("user_app.exs", "import Config\n" <> compile)
    key = :"#{app}.categories"

    assert config[:goodbase][:extra_mcp_components][key] ==
             Module.concat(module, MCP.CategoryTools)

    assert config[:goodbase][:extra_data_migrations][key] ==
             {"#{app}.categories", Module.concat(module, Categories.Grants)}

    for path <- Path.wildcard(Path.join(tmp_dir, "apps/#{app}/{lib,priv,test}/**/*.{ex,exs}")) do
      Code.string_to_quoted!(File.read!(path), file: path)
    end
  end

  test "a second --api resource prints its routes instead of replacing the API router",
       %{tmp_dir: tmp_dir, app: app} do
    router = Path.join(tmp_dir, "apps/#{app}/lib/#{app}_web/api_router.ex")
    File.mkdir_p!(Path.dirname(router))
    File.write!(router, "# the team's router\n")

    assert :ok =
             run_in(tmp_dir, [
               "Person",
               "name:string",
               "--plural",
               "people",
               "--app",
               app,
               "--api"
             ])

    assert File.read!(router) == "# the team's router\n"
    steps = next_steps()
    assert steps =~ ~s(get "/people/:id", PersonController, :show)
    refute steps =~ "config :goodbase_web, :api_router"
  end

  test "the generated permissions join the catalog through the printed key",
       %{tmp_dir: tmp_dir, app: app} do
    module = "Custom#{System.unique_integer([:positive])}"

    File.write!(
      Path.join(tmp_dir, "apps/#{app}/mix.exs"),
      "defmodule #{module}.MixProject do\nend\n"
    )

    assert :ok = run_in(tmp_dir, ["Request", "title:string", "--app", app])

    [{feature, _}] =
      Code.compile_file(Path.join(tmp_dir, "apps/#{app}/lib/#{app}/requests/permissions.ex"))

    on_exit(fn ->
      :code.purge(feature)
      :code.delete(feature)
    end)

    assert inspect(feature) == "#{module}.Requests.Permissions"

    {runtime, _} = config_blocks(next_steps())
    config = Config.Reader.eval!("user_app.runtime.exs", "import Config\n" <> runtime)

    TestEnv.put_env_on_exit(
      :goodbase,
      :extra_permission_features,
      config[:goodbase][:extra_permission_features]
    )

    assert Catalog.validate!() == :ok
    assert MapSet.subset?(MapSet.new(~w(requests:view requests:manage)), Catalog.names())
  end

  test "backfills existing and rollout accounts once without granting custom roles", %{
    tmp_dir: tmp_dir,
    app: app
  } do
    GoodBase.DataCase.setup_sandbox(%{async: false})
    account = account_fixture()
    role_fixture(account)
    run_in(tmp_dir, ["Request", "title:string", "--app", app, "--table", "#{app}_requests"])
    dir = Path.join(tmp_dir, "apps/#{app}")
    [path] = Path.wildcard(Path.join(dir, "priv/repo/migrations/*.exs"))
    [{migration, _}] = Code.compile_file(path)
    [{feature, _}] = Code.compile_file(Path.join(dir, "lib/#{app}/requests/permissions.ex"))
    [{grants, _}] = Code.compile_file(Path.join(dir, "lib/#{app}/requests/grants.ex"))

    on_exit(fn ->
      for mod <- [migration, feature, grants] do
        :code.purge(mod)
        :code.delete(mod)
      end
    end)

    Runner.run(Repo, Repo.config(), 1, migration, :forward, :up, :up, log: false)

    expected =
      for role <- ~w(admin member),
          permission <- ~w(requests:manage requests:view),
          do: [role, permission]

    assert grants_for(account) == expected
    late = account_fixture()
    assert grants_for(late) == []
    features = Application.get_env(:goodbase, :extra_permission_features, [])

    TestEnv.put_env_on_exit(:goodbase, :extra_permission_features, [
      {:requests, feature} | features
    ])

    assert %{phase: :post_deploy, policy: :once} = grants.__data_migration__()
    assert {:done, _} = grants.run_batch(%{}, nil, 500)
    assert grants_for(late) == expected
    assert grants_for(account) == expected
  end

  defp grants_for(account) do
    Repo.query!(
      """
      SELECT r.template_key, p.permission FROM roles r JOIN role_permissions p ON p.role_id = r.id
      WHERE r.account_id = $1 AND p.permission LIKE 'requests:%' ORDER BY 1, 2
      """,
      [Ecto.UUID.dump!(account.id)]
    ).rows
  end

  test "--force replaces the earlier migration instead of adding one", %{
    tmp_dir: tmp_dir,
    app: app
  } do
    args = ["Request", "title:string", "--app", app]
    assert :ok = run_in(tmp_dir, args)
    [migration] = Path.wildcard(Path.join(tmp_dir, "apps/#{app}/priv/repo/migrations/*.exs"))
    File.write!(migration, "# edited\n")

    assert_raise Mix.Error, ~r/already exist; pass --force/, fn -> run_in(tmp_dir, args) end
    assert File.read!(migration) == "# edited\n"

    assert :ok = run_in(tmp_dir, args ++ ["--force"])

    assert [^migration] =
             Path.wildcard(Path.join(tmp_dir, "apps/#{app}/priv/repo/migrations/*.exs"))

    assert File.read!(migration) =~ "create table(:requests"
  end

  test "refuses bad input and tables another migration already creates",
       %{tmp_dir: tmp_dir, app: app} do
    migrations = Path.join(tmp_dir, "apps/other/priv/repo/migrations")
    File.mkdir_p!(migrations)
    File.write!(Path.join(migrations, "1_files.exs"), "create table(:files, primary_key: false)")

    for {args, message} <- [
          {["File", "name:string", "--app", app], ~r/table files is already used by/},
          {["Request", "title:string", "--app", "goodbase_web"], ~r/upstream app/},
          {["Request", "title:string", "--app", "missing"], ~r/apps\/missing\/mix.exs/},
          {["Request", "title:string"], ~r/missing --app/},
          {["Request", "--app", app], ~r/at least one field/},
          {["request", "title:string", "--app", app], ~r/invalid schema name/},
          {["Request", "title:strng", "--app", app], ~r/invalid field "title:strng"/},
          {["Request", "account_id:string", "--app", app], ~r/generated for you/},
          {["Request", "title:string", "title:text", "--app", app], ~r/only once/},
          {["Request", "title:string", "--app", app, "--nope"], ~r/unknown option/}
        ] do
      assert_raise Mix.Error, message, fn -> run_in(tmp_dir, args) end
    end

    assert_raise Mix.Error, ~r/permission feature "files" already exists/, fn ->
      run_in(tmp_dir, ["File", "name:string", "--table", "stored_files", "--app", app])
    end

    assert generated(tmp_dir, app) == []

    assert :ok =
             run_in(tmp_dir, ["File", "name:string", "--plural", "stored_files", "--app", app])

    assert File.exists?(Path.join(tmp_dir, "apps/#{app}/lib/#{app}/stored_files.ex"))
  end

  defp config_blocks(steps) do
    [_, rest] = String.split(steps, "2. Add to config/user_app.runtime.exs")
    [runtime, rest] = String.split(rest, "Add to config/user_app.exs")
    [compile, _] = String.split(rest, "3. Migrate")
    {code(runtime), code(compile)}
  end

  defp code(text) do
    text
    |> String.split("\n")
    |> Enum.drop_while(&(not String.starts_with?(&1, "    config")))
    |> Enum.join("\n")
  end
end
