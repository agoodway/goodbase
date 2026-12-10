defmodule GoodBase.PgRest do
  @moduledoc """
  Optional, default-off PostgREST v14-compatible REST API powered by `PgRest`.

  Leave `config :goodbase_pgrest, enabled: false` (the default) to start nothing
  and expose no endpoints. Enable it in `config/user_app.exs`, declare resources
  with `GoodBase.PgRest.Resource` (and optional RPCs with
  `GoodBase.PgRest.Function`), and register `GoodBase.PgRestWeb.Plug` under
  `config :goodbase_web, :pre_parser_plugs`.
  """

  alias GoodBase.PgRest.Config

  @doc "Whether the PgRest app is enabled."
  @spec enabled?() :: boolean()
  def enabled?, do: Config.enabled?()

  @doc "Configured mount path (default `\"/rest/v1\"`)."
  @spec mount_path() :: String.t()
  def mount_path, do: Config.mount_path()

  @doc "Configured `PgRest.Registry` name (default `GoodBase.PgRest.Registry`)."
  @spec registry() :: atom()
  def registry, do: Config.registry()

  @doc "Reloads the active `PgRest.Registry` snapshot."
  @spec reload() :: :ok | {:error, term()}
  def reload, do: PgRest.Registry.reload(registry())
end
