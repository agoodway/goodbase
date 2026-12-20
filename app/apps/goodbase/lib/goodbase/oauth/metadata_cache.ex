defmodule GoodBase.Oauth.MetadataCache do
  @moduledoc """
  Cache of Client ID Metadata Document fetch results in `GoodBase.Cache`,
  keyed by URL with the TTL from the `cache:oauth_metadata_ttl_seconds` app
  setting (configured via `config :goodbase, GoodBase.Oauth,
  cimd_cache_ttl_seconds: ...`).
  """

  alias GoodBase.{Cache, Settings}

  @doc "Return a cached result or compute, store, and return `fun.(url)`."
  @spec fetch(String.t(), (String.t() -> term())) :: term()
  def fetch(url, fun) when is_binary(url) and is_function(fun, 1) do
    case Settings.get("cache:oauth_metadata_ttl_seconds") do
      seconds when seconds > 0 ->
        Cache.read_through(cache_key(url), fn -> fun.(url) end, ttl: :timer.seconds(seconds))

      _zero ->
        fun.(url)
    end
  end

  @doc "Evicts the cached metadata document for `url` across nodes."
  @spec delete(String.t()) :: :ok
  def delete(url) when is_binary(url) do
    Cache.delete!(cache_key(url))
  end

  defp cache_key(url), do: {:oauth_metadata, url}
end
