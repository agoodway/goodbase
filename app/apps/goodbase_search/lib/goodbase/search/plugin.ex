defmodule GoodBase.Search.Plugin do
  @moduledoc "Installation-wide Search contributions for library hosts."
  alias GoodBase.PgFlow.PluginGroup
  alias GoodBase.{Search, SearchWeb}

  @doc "Public migrations stay under the host repository."
  def manifest do
    %{
      "format" => 1,
      "id" => "goodbase.search",
      "version" => to_string(Application.spec(:goodbase_search, :vsn)),
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }
  end

  @doc "Search dispatches through Phoenix and the palette hook."
  def handle(_, _, _, _), do: {:error, :unavailable}

  @doc "Keep queue enrollment independent of the timer and the model configuration."
  def registrations do
    [
      row(:workload_source, %{module: Search.Application}),
      row(:runtime, %{scope: :node, startup: :required, supervisor: Search.Application}),
      row(
        :pgflow_group,
        %{module: Search.Indexing.Job, workload: {:goodbase_search, :drain}},
        "search_drain"
      ),
      row(
        :pgflow_group,
        %{module: Search.Vectors.Job, workload: {:goodbase_search, :vectors}},
        "search_vectors"
      ),
      row(:permission_feature, %{module: Search.PaidPermissions}),
      row(:hook_provider, %{module: SearchWeb.Palette}),
      row(:command_palette_provider, %{hook: "search.palette"}),
      row(:admin_router, %{module: SearchWeb.Router, prefix: "/admin/search"}),
      row(:admin_navigation, %{item: :search, label: "Search", path: "/admin/search"}),
      owned(:api_router, "api", %{
        module: SearchWeb.ApiRouter,
        prefix: "/api/v1/search",
        policy: :search
      })
    ] ++ tools()
  end

  defp tools do
    if Application.get_env(:goodbase_search, :mcp_enabled, false),
      do: [owned(:mcp_component, "tools", %{module: Search.Tools, policy: "access"})],
      else: []
  end

  defp owned(kind, capability, options),
    do: %{kind: kind, options: options, key: "search", capability: capability, owns: true}

  defp row(kind, options, key \\ "search"),
    do: %{kind: kind, options: options, key: key, capability: nil}

  @doc "Whether the umbrella owns the application lifecycle."
  def umbrella?, do: match?({Search.Application, _}, Application.spec(:goodbase_search, :mod))

  @doc "Revalidate installation authority for each packaged worker attempt."
  def execute(job, input, context, fun) do
    if umbrella?() do
      fun.()
    else
      PluginGroup.run!(job, :job, input, context, fn ->
        # Keep the installation lock while Search commits its own claims before provider calls.
        Task.Supervisor.async(Search.Tasks, fun) |> Task.await(:infinity)
      end)
    end
  end
end
