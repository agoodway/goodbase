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
  alias GoodBaseWeb.Plugs.ConfiguredPlugs

  @doc false
  def native do
    for row <- GoodBaseWeb.PluginEndpoint.enabled(:browser_plug, :browser_plugs),
        do: {row.options.module, []}
  end

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(conn, _opts) do
    ConfiguredPlugs.call(conn, :browser_plugs)
  end
end
