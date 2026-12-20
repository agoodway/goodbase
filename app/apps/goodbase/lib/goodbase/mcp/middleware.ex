defmodule GoodBase.MCP.Middleware do
  @moduledoc "Wraps an authorized operation. Pass the request to next or return a handler result."
  alias GoodBase.MCP
  @callback call(MCP.Context.t(), map(), (map() -> term())) :: term()

  @doc "Wraps an authorized request with the configured middleware."
  @spec run(map(), (map() -> term())) :: term()
  def run(request, next) do
    case MCP.middleware() do
      [] ->
        next.(request)

      modules ->
        context = MCP.Context.current()

        chain =
          Enum.reduce(Enum.reverse(modules), next, fn mod, inner ->
            &mod.call(context, &1, inner)
          end)

        chain.(request)
    end
  end
end
