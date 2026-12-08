defmodule GoodBase.Oauth.MetadataCacheTest do
  use ExUnit.Case, async: false

  import GoodBase.OauthHelpers

  alias GoodBase.Oauth.MetadataCache

  setup do
    MetadataCache.reset()
    :ok
  end

  test "cache hits skip the fetch function until TTL expires" do
    url = "https://client.example/oauth/client.json"
    counter = :atomics.new(1, [])

    fun = fn ^url ->
      :atomics.add_get(counter, 1, 1)
      {:ok, %{"client_id" => url}}
    end

    assert {:ok, %{"client_id" => ^url}} = MetadataCache.fetch(url, fun)
    assert {:ok, %{"client_id" => ^url}} = MetadataCache.fetch(url, fun)
    assert :atomics.get(counter, 1) == 1

    put_oauth_env(cimd_cache_ttl_ms: 0)

    MetadataCache.reset()
    assert {:ok, %{"client_id" => ^url}} = MetadataCache.fetch(url, fun)
    assert {:ok, %{"client_id" => ^url}} = MetadataCache.fetch(url, fun)
    assert :atomics.get(counter, 1) == 3
  end

  test "error results are cached by URL" do
    url = "https://client.example/missing.json"
    counter = :atomics.new(1, [])

    fun = fn ^url ->
      :atomics.add_get(counter, 1, 1)
      {:error, :fetch_failed}
    end

    assert {:error, :fetch_failed} = MetadataCache.fetch(url, fun)
    assert {:error, :fetch_failed} = MetadataCache.fetch(url, fun)
    assert :atomics.get(counter, 1) == 1
  end

  test "cache table survives the fetching process" do
    url = "https://client.example/oauth/client.json"
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        result = MetadataCache.fetch(url, fn ^url -> {:ok, %{"client_id" => url}} end)
        send(parent, {:result, result})
      end)

    assert_receive {:result, {:ok, %{"client_id" => ^url}}}
    assert_receive {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :noproc]

    assert {:ok, %{"client_id" => ^url}} =
             MetadataCache.fetch(url, fn _ -> flunk("should be cached after owner exit") end)
  end
end
