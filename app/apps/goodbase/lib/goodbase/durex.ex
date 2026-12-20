defmodule GoodBase.Durex do
  @moduledoc """
  GenServer state checkpointing backed by [Durex](https://github.com/agoodway/durex).

  Preconfigured to store checkpoints in PostgreSQL through `GoodBase.Repo`
  (`Durex.Store.Postgres`, table `durex.checkpoints`), so user apps can add
  crash recovery and node-migration state persistence to GenServers and
  `GoodBase.Horde` workers without standing up Redis or object storage.

  Configure under `config :goodbase, GoodBase.Durex` in `config/user_app.exs`:

    * `:enabled` - whether `GoodBase.Durex.Store` persists and restores
      checkpoints. Defaults to `true`. Overridden by `DUREX_ENABLED` at runtime.
    * `:store` - the backing `Durex.Store` module delegated to by
      `GoodBase.Durex.Store`. Defaults to `Durex.Store.Postgres`. Swap to
      `Durex.Store.Redis`, `Durex.Store.Tigris`, or a custom `Durex.Store`
      module without editing individual GenServers.

  Also set `config :durex, :app_name, :my_app` in `config/user_app.exs` to
  namespace checkpoint keys to your product, and optionally configure
  `config :durex, Durex.Store.Postgres, prefix: "durex"` or another store's
  credentials.

  Use `GoodBase.Durex.Store` in your GenServer to inherit the configured store
  and `:enabled` switch, or pass a concrete store module such as
  `Durex.Store.Postgres` directly:

      defmodule MyApp.SessionWorker do
        use GenServer
        use Durex,
          store: GoodBase.Durex.Store,
          interval: 30_000,
          ttl: 300,
          version: 1
      end
  """

  alias GoodBase.Durex.PruneExpired

  @events [
    [:durex, :checkpoint, :write],
    [:durex, :checkpoint, :write_failed],
    [:durex, :checkpoint, :skipped],
    [:durex, :restore, :ok],
    [:durex, :restore, :failed]
  ]

  @doc "Whether checkpointing through `GoodBase.Durex.Store` is enabled. Defaults to `true`."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true) != false

  @doc """
  Returns the backing `Durex.Store` module used by `GoodBase.Durex.Store`.

  Defaults to `Durex.Store.Postgres`.
  """
  @spec store() :: module()
  def store, do: Keyword.get(config(), :store, Durex.Store.Postgres)

  @doc """
  Telemetry event names emitted by Durex.

  Pass to `GoodBase.DebugLog.register(capture: GoodBase.Durex.events())` to
  record checkpoint writes, skips, and restores in the debug log.
  """
  @spec events() :: [:telemetry.event_name()]
  def events, do: @events

  @doc """
  Deletes expired checkpoint rows from the configured PostgreSQL store.

  Returns `%{"deleted" => count}`.
  """
  @spec prune_expired() :: map()
  def prune_expired, do: PruneExpired.run()

  defp config, do: Application.get_env(:goodbase, __MODULE__, [])
end
