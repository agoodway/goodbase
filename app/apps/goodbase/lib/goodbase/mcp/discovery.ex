defmodule GoodBase.MCP.Discovery do
  @moduledoc false
  @behaviour Arbor.MCP.Server.Middleware

  alias Arbor.MCP.Server.Middleware
  alias Arbor.MCP.Types
  alias GoodBase.MCP.{Context, Policy}

  @typep catalog :: %{tools: [Types.tool()], resources: [Types.resource()]}

  @typedoc "The runtime binds its audience, unpaged selector and compiled declarations once."
  @type options :: %{
          audience: Policy.audience(),
          select: (Policy.audience(), Context.t(), map() -> {:ok, catalog()} | {:error, term()}),
          extensions: (MapSet.t(String.t()) -> map())
        }

  @impl true
  @spec call(Middleware.request(), Middleware.next(), options()) :: Middleware.result()
  def call(request, next, opts) do
    case next.(request) do
      {:ok, %{"capabilities" => capabilities} = result}
      when request.method in ["initialize", "server/discover"] ->
        extensions = opts.extensions.(tool_names(request, opts))
        {:ok, %{result | "capabilities" => merge_extensions(capabilities, extensions)}}

      other ->
        other
    end
  end

  defp tool_names(request, opts) do
    with %Context{} = caller <- request.context.application_context,
         %{} = capabilities <- client_capabilities(request),
         {:ok, %{tools: tools}} <- opts.select.(opts.audience, caller, capabilities) do
      MapSet.new(tools, & &1.name)
    else
      _unavailable -> MapSet.new()
    end
  end

  defp client_capabilities(%{method: "initialize", params: params}), do: params["capabilities"]
  defp client_capabilities(request), do: request.context.client_capabilities

  defp merge_extensions(base, extensions) when map_size(extensions) == 0, do: base

  defp merge_extensions(base, extensions) do
    Map.update(base, "extensions", extensions, &Map.merge(extensions, &1))
  end
end
