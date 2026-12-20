defmodule GoodBaseWeb.Plugs.EndpointPlugs do
  @moduledoc """
  Runs configured plugs inside `GoodBaseWeb.Endpoint` before `Plug.Parsers`.

  Plugs are configured as a keyword list of `key: {PlugModule, opts}` under
  `config :goodbase_web, :pre_parser_plugs`. Keyword config merges by key;
  `key: false` disables an entry. Entries whose module is not loaded or does
  not export `call/2` are skipped, so optional upstream apps and user apps
  can register raw-body plugs, static mounts, health checks or blockers
  without editing `GoodBaseWeb.Endpoint`. Admitted native plugs run next, only
  at their validated mount prefixes. A host entry overrides the same native key.
  """

  @behaviour Plug
  alias GoodBaseWeb.Plugs.ConfiguredPlugs

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    ConfiguredPlugs.call(conn, :pre_parser_plugs)
  end

  @doc "Returns the enabled, loaded `{plug, opts}` pairs in config order."
  @spec configured_plugs() :: [{module(), term()}]
  def configured_plugs do
    case Application.get_env(:goodbase_web, :pre_parser_plugs, []) do
      plugs when is_list(plugs) ->
        for {key, {mod, opts}} when is_atom(key) and is_atom(mod) <- plugs,
            Code.ensure_loaded?(mod) and function_exported?(mod, :call, 2) and
              function_exported?(mod, :init, 1),
            do: {mod, opts}

      _other ->
        []
    end
  end
end
