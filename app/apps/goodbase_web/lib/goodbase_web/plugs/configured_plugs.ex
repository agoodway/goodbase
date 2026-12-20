defmodule GoodBaseWeb.Plugs.ConfiguredPlugs do
  @moduledoc "Executes a configured pipeline in order, caching plug initialization and respecting halts."
  @behaviour Plug
  alias GoodBaseWeb.Plugs.{BrowserPlugs, EndpointPlugs, PlugCache}

  @impl Plug
  @spec init(atom()) :: atom()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), atom()) :: Plug.Conn.t()
  def call(conn, key) do
    native =
      case key do
        :post_session_plugs -> GoodBaseWeb.PluginMount.post_session_plugs(conn)
        :pre_parser_plugs -> GoodBaseWeb.PluginEndpoint.early(conn)
        :browser_plugs -> BrowserPlugs.native()
        _ -> []
      end

    Enum.reduce_while(configured_plugs(key) ++ native, conn, fn {module, opts}, acc ->
      next = module.call(acc, PlugCache.fetch_init(module, opts))
      if next.halted, do: {:halt, next}, else: {:cont, next}
    end)
  end

  defp configured_plugs(:pre_parser_plugs), do: EndpointPlugs.configured_plugs()

  defp configured_plugs(key) do
    case Application.get_env(:goodbase_web, key, []) do
      entries when is_list(entries) ->
        for entry <- entries,
            {:ok, spec} <- [parse_entry(entry)],
            do: spec

      _other ->
        []
    end
  end

  defp parse_entry({key, {module, opts}})
       when is_atom(key) and is_atom(module) and not is_boolean(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :call, 2),
      do: {:ok, {module, opts}},
      else: :skip
  end

  defp parse_entry({key, module})
       when is_atom(key) and is_atom(module) and not is_boolean(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :call, 2),
      do: {:ok, {module, []}},
      else: :skip
  end

  defp parse_entry(_other), do: :skip
end
