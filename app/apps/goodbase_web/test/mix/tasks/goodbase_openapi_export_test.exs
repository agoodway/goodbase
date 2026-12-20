defmodule Mix.Tasks.Goodbase.Openapi.ExportTest do
  use ExUnit.Case, async: false

  alias GoodBaseWeb.ApiSpec
  alias Mix.Tasks.Goodbase.Openapi.Export

  defmodule Elixir.GoodBaseReportsWeb.Controller do
    defdelegate init(opts), to: UserAppWeb.Api.WidgetController
    defdelegate call(conn, opts), to: UserAppWeb.Api.WidgetController
    defdelegate open_api_operation(action), to: UserAppWeb.Api.WidgetController
    defdelegate __api_access__(), to: UserAppWeb.Api.WidgetController
  end

  defmodule ReportsRouter do
    use GoodBaseWeb.ApiRouter
    get "/api/v1/reports", Elixir.GoodBaseReportsWeb.Controller, :index
  end

  test "a product named good_base_reports owns its operations" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase_web, :api_router, ReportsRouter)
    assert Map.has_key?(ApiSpec.spec(:app).paths, "/api/v1/reports")
    refute Map.has_key?(ApiSpec.spec(:upstream).paths, "/api/v1/reports")
  end

  @moduletag :tmp_dir

  test "scopes operations before resolving shared and product schemas", %{tmp_dir: dir} do
    previous = Application.get_env(:goodbase_web, :api_router)
    Application.put_env(:goodbase_web, :api_router, UserAppWeb.ApiRouter)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:goodbase_web, :api_router, previous),
        else: Application.delete_env(:goodbase_web, :api_router)
    end)

    file = Path.join(dir, "spec.json")
    Export.run([file])
    full = Jason.decode!(File.read!(file))

    assert full ==
             ApiSpec.spec()
             |> OpenApiSpex.OpenApi.to_map(vendor_extensions: false)
             |> Jason.encode!()
             |> Jason.decode!()

    Export.run(["--scope", "app", file])
    app = Jason.decode!(File.read!(file))
    assert Map.keys(app["paths"]) == ["/api/v1/widgets"]
    widgets = app["paths"]["/api/v1/widgets"]
    assert widgets["get"]["x-goodbase"] == %{"kind" => "query", "resource" => "widgets"}
    assert widgets["get"]["x-access"]["permission"] == "members:view"
    assert widgets["post"]["x-goodbase"]["invalidates"] == ["widgets"]
    assert app["components"]["schemas"]["ErrorResponse"]
    assert app["components"]["schemas"]["WidgetListResponse"]
    assert app["components"]["schemas"]["Widget"]
    refute app["components"]["schemas"]["MeResponse"]

    Export.run(["--scope", "upstream", file])
    upstream = Jason.decode!(File.read!(file))
    assert upstream["paths"]["/api/v1/me"] == full["paths"]["/api/v1/me"]

    assert upstream["paths"]["/api/v1/socket_token"]["post"]["x-goodbase"]["cache"]["persist"] ==
             false

    refute upstream["paths"]["/api/v1/widgets"]
    refute upstream["components"]["schemas"]["WidgetListResponse"]

    Export.run(["--scope", "plugin", "--plugin", "goodbase.unknown", file])
    empty_plugin = Jason.decode!(File.read!(file))
    assert empty_plugin["paths"] == %{}

    assert_raise Mix.Error, ~r/--plugin PLUGIN_ID/, fn ->
      Export.run(["--scope", "plugin", file])
    end

    assert_raise Mix.Error, ~r/--plugin may only be used/, fn ->
      Export.run(["--scope", "upstream", "--plugin", "goodbase.crm", file])
    end
  end
end
