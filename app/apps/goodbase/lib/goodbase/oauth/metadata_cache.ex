defmodule GoodBase.Oauth.MetadataCache do
  @moduledoc """
  Supervised ETS cache of Client ID Metadata Document fetch results, keyed by URL.
  """

  use GenServer

  @table :goodbase_cimd_cache

  @doc "Starts the cache owner that creates the named ETS table."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(_opts) do
    table = :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, table}
  end

  @doc "Return a cached result or compute, store, and return `fun.(url)`."
  @spec fetch(String.t(), (String.t() -> term())) :: term()
  def fetch(url, fun) when is_binary(url) and is_function(fun, 1) do
    case lookup(url) do
      {:ok, result} -> result
      :miss -> store(url, fun.(url))
    end
  end

  @doc "Drop all cached metadata documents."
  @spec reset() :: :ok
  def reset do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _tid -> true = :ets.delete_all_objects(@table)
    end

    :ok
  end

  defp lookup(url) do
    case :ets.lookup(@table, url) do
      [{^url, result, expires_at}] -> cached_result(result, expires_at)
      [] -> :miss
    end
  end

  defp cached_result(result, expires_at) do
    if System.monotonic_time(:millisecond) < expires_at, do: {:ok, result}, else: :miss
  end

  defp store(url, result) do
    expires_at = System.monotonic_time(:millisecond) + ttl_ms()
    true = :ets.insert(@table, {url, result, expires_at})
    result
  end

  defp ttl_ms do
    :goodbase
    |> Application.fetch_env!(GoodBase.Oauth)
    |> Keyword.get(:cimd_cache_ttl_ms, 60_000)
  end
end
