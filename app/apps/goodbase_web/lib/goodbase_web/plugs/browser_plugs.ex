defmodule GoodBaseWeb.Plugs.BrowserPlugs do
  @moduledoc """
  Runs additional plugs configured under `config :goodbase_web, :browser_plugs`
  at the end of the `:browser` pipeline, after `:fetch_current_scope_for_user`.

  Entries are a keyword list of `key: Module` or `key: {Module, opts}`. Keyword
  config merges by key, so optional upstream apps and a user app add plugs
  without clobbering each other; `key: false` removes an entry. Execution stops
  as soon as a plug halts the connection.
  """
  @behaviour Plug

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(conn, _opts) do
    Enum.reduce_while(configured_plugs(), conn, fn {module, opts}, acc ->
      next = module.call(acc, module.init(opts))
      if next.halted, do: {:halt, next}, else: {:cont, next}
    end)
  end

  defp configured_plugs do
    case Application.get_env(:goodbase_web, :browser_plugs, []) do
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
