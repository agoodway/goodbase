defmodule GoodBase.Oauth.MetadataCacheTest do
  # Not async: mutates global GoodBase.Oauth application env for TTL tests.
  use ExUnit.Case, async: false

  @moduletag :mcp
  @moduletag :oauth

  import GoodBase.OauthHelpers

  alias GoodBase.Cache
  alias GoodBase.Oauth.MetadataCache

  setup do
    cache = Module.concat(__MODULE__, :"Cache#{System.unique_integer([:positive])}")
    start_supervised!({Cache, name: cache, bypass_mode: false})
    %{cache: cache}
  end

  test "cache hits skip the fetch function until TTL is zero or evicted", %{cache: cache} do
    url = "https://client.example/oauth/client.json"
    counter = :atomics.new(1, [])

    fun = fn ^url ->
      :atomics.add_get(counter, 1, 1)
      {:ok, %{"client_id" => url}}
    end

    Cache.with_dynamic_cache(cache, fn ->
      assert {:ok, %{"client_id" => ^url}} = MetadataCache.fetch(url, fun)
      assert {:ok, %{"client_id" => ^url}} = MetadataCache.fetch(url, fun)
      assert :atomics.get(counter, 1) == 1

      assert :ok = MetadataCache.delete(url)
      assert {:ok, %{"client_id" => ^url}} = MetadataCache.fetch(url, fun)
      assert :atomics.get(counter, 1) == 2

      put_oauth_env(cimd_cache_ttl_seconds: 0)

      assert {:ok, %{"client_id" => ^url}} = MetadataCache.fetch(url, fun)
      assert {:ok, %{"client_id" => ^url}} = MetadataCache.fetch(url, fun)
      assert :atomics.get(counter, 1) == 4
    end)
  end

  test "error results are cached by URL", %{cache: cache} do
    url = "https://client.example/missing.json"
    counter = :atomics.new(1, [])

    fun = fn ^url ->
      :atomics.add_get(counter, 1, 1)
      {:error, :fetch_failed}
    end

    Cache.with_dynamic_cache(cache, fn ->
      assert {:error, :fetch_failed} = MetadataCache.fetch(url, fun)
      assert {:error, :fetch_failed} = MetadataCache.fetch(url, fun)
      assert :atomics.get(counter, 1) == 1
    end)
  end

  test "cached entry survives the fetching process", %{cache: cache} do
    url = "https://client.example/oauth/client.json"
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        result =
          Cache.with_dynamic_cache(cache, fn ->
            MetadataCache.fetch(url, fn ^url -> {:ok, %{"client_id" => url}} end)
          end)

        send(parent, {:result, result})
      end)

    assert_receive {:result, {:ok, %{"client_id" => ^url}}}
    assert_receive {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :noproc]

    Cache.with_dynamic_cache(cache, fn ->
      assert {:ok, %{"client_id" => ^url}} =
               MetadataCache.fetch(url, fn _ -> flunk("should be cached after owner exit") end)
    end)
  end
end
