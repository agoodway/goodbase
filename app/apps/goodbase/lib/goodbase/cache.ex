defmodule GoodBase.Cache do
  @moduledoc """
  Shared application cache backed by Nebulex.

  Uses `Nebulex.Adapters.Coherent` by default: reads hit local ETS with no
  network hop, and mutations broadcast invalidation events to other nodes over
  `GoodBase.PubSub`.

  For cache-aside reads, use `read_through/3` so populating a node's local
  cache on a miss does not invalidate other nodes. On writes, call `delete!/1`
  (or `put!/3`) so every node drops stale entries.

  A user app can swap the adapter at compile time in `config/user_app.exs`:

      config :goodbase, GoodBase.Cache, adapter: Nebulex.Adapters.Local

  Tests run with `bypass_mode: true` by default so `async: true` tests stay
  isolated. Tests that exercise caching can start a dynamic instance with
  `bypass_mode: false` and run inside `with_dynamic_cache/2`.
  """

  @adapter Application.compile_env(
             :goodbase,
             [__MODULE__, :adapter],
             Nebulex.Adapters.Coherent
           )

  use Nebulex.Cache,
    otp_app: :goodbase,
    adapter: @adapter

  alias GoodBase.Settings
  alias Nebulex.Event.CacheEntryEvent

  @doc "Whether read-through caching is enabled (via the `cache:enabled` app setting)."
  @spec enabled?() :: boolean()
  def enabled?, do: Settings.get("cache:enabled")

  @doc """
  Flushes the cache locally when `cache:enabled` is turned off, so stale entries
  are not served if caching is later turned back on.
  """
  @spec sync_enabled() :: :ok
  def sync_enabled do
    if not enabled?() and running?() do
      _ = delete_all!([], telemetry_metadata: %{broadcast: false})
    end

    :ok
  end

  @doc """
  Returns the cached value for `key`, or calls `loader` and stores its result
  locally without broadcasting an invalidation event to peer nodes.

  When `cache:enabled` is off, calls `loader` directly without touching the
  cache. Accepts any `Nebulex.Cache.get_or_store!/3` option such as `:ttl`.
  """
  @spec read_through(Nebulex.Cache.key(), (-> value), keyword()) :: value when value: term()
  def read_through(key, loader, opts \\ []) when is_function(loader, 0) and is_list(opts) do
    if enabled?() do
      opts =
        Keyword.update(opts, :telemetry_metadata, %{broadcast: false}, fn
          %{} = metadata -> Map.put(metadata, :broadcast, false)
        end)

      get_or_store!(key, loader, opts)
    else
      loader.()
    end
  end

  @doc """
  Stores `value` under `key` on the local node without broadcasting an
  invalidation event to peer nodes.

  When `cache:enabled` is off, returns `:ok` without touching the cache.
  Accepts any `Nebulex.Cache.put!/3` option such as `:ttl`.
  """
  @spec put_local!(Nebulex.Cache.key(), term(), keyword()) :: :ok
  def put_local!(key, value, opts \\ []) when is_list(opts) do
    if enabled?() do
      opts =
        Keyword.update(opts, :telemetry_metadata, %{broadcast: false}, fn
          %{} = metadata -> Map.put(metadata, :broadcast, false)
        end)

      put!(key, value, opts)
    else
      :ok
    end
  end

  defp running? do
    cache = get_dynamic_cache()
    is_pid(cache) or (is_atom(cache) and Process.whereis(cache) != nil)
  end

  @doc """
  Routes `Nebulex.Streams` cache events to invalidation partitions.

  Discards local TTL expirations and read-through fills tagged with
  `broadcast: false`, and hashes every other event by its target so mutations
  to the same key stay ordered on one partition.
  """
  @spec stream_hash(CacheEntryEvent.t()) :: non_neg_integer() | :none
  def stream_hash(%CacheEntryEvent{type: :expired}), do: :none

  def stream_hash(%CacheEntryEvent{metadata: %{extra_metadata: %{broadcast: false}}}),
    do: :none

  def stream_hash(%CacheEntryEvent{target: target, metadata: %{partitions: partitions}}) do
    :erlang.phash2(target, partitions)
  end
end
