defmodule GoodBase.Oauth.MetadataDocumentTest do
  use ExUnit.Case, async: true

  @moduletag :mcp

  alias GoodBase.Oauth.MetadataDocument

  @url "https://client.example/oauth/client.json"

  test "valid document identity is accepted" do
    document = %{
      "client_id" => @url,
      "client_name" => "Example",
      "redirect_uris" => ["http://127.0.0.1/callback"]
    }

    assert {:ok, ^document} =
             MetadataDocument.fetch(@url,
               dns: fn _ -> {:ok, [{1, 2, 3, 4}]} end,
               http: fn _url, _ips ->
                 {:ok,
                  %{
                    status: 200,
                    headers: %{"content-type" => ["application/json"]},
                    body: Jason.encode!(document)
                  }}
               end
             )
  end

  test "cross-origin redirect is rejected" do
    assert {:error, :redirect_forbidden} =
             MetadataDocument.fetch(@url,
               dns: fn _ -> {:ok, [{1, 2, 3, 4}]} end,
               http: fn _url, _ips -> {:error, :redirect_forbidden} end
             )
  end

  test "wrong content type is rejected" do
    assert {:error, :invalid_content_type} =
             MetadataDocument.fetch(@url,
               dns: fn _ -> {:ok, [{1, 2, 3, 4}]} end,
               http: fn _url, _ips ->
                 {:ok,
                  %{
                    status: 200,
                    headers: %{"content-type" => ["text/html"]},
                    body: "{}"
                  }}
               end
             )
  end

  test "oversized body is rejected" do
    body = String.duplicate("a", 20_000)

    assert {:error, :oversized_body} =
             MetadataDocument.fetch(@url,
               dns: fn _ -> {:ok, [{1, 2, 3, 4}]} end,
               http: fn _url, _ips ->
                 {:ok,
                  %{
                    status: 200,
                    headers: %{"content-type" => ["application/json"]},
                    body: body
                  }}
               end
             )
  end

  test "decoded map bodies are still size-checked" do
    document = %{
      "client_id" => @url,
      "redirect_uris" => ["http://127.0.0.1/callback"],
      "pad" => String.duplicate("a", 20_000)
    }

    assert {:error, :oversized_body} =
             MetadataDocument.fetch(@url,
               dns: fn _ -> {:ok, [{1, 2, 3, 4}]} end,
               http: fn _url, _ips ->
                 {:ok,
                  %{
                    status: 200,
                    headers: %{"content-type" => ["application/json"]},
                    body: document
                  }}
               end
             )
  end

  test "private, loopback, and link-local destinations are rejected" do
    for ip <- [{127, 0, 0, 1}, {10, 0, 0, 1}, {192, 168, 1, 1}, {169, 254, 1, 1}, {172, 16, 0, 1}] do
      assert {:error, :unsafe_destination} =
               MetadataDocument.fetch(@url, dns: fn _ -> {:ok, [ip]} end)
    end
  end

  test "NAT64, 6to4, benchmarking and IETF protocol addresses are rejected" do
    for ip <- [
          # 64:ff9b::/96, NAT64 of 127.0.0.1
          {0x64, 0xFF9B, 0, 0, 0, 0, 0x7F00, 0x0001},
          # 2002::/16, 6to4 of 10.0.0.1
          {0x2002, 0x0A00, 0x0001, 0, 0, 0, 0, 1},
          # 198.18.0.0/15
          {198, 18, 0, 1},
          {198, 19, 255, 254},
          # 192.0.0.0/24
          {192, 0, 0, 1},
          {192, 0, 0, 170}
        ] do
      assert {:error, :unsafe_destination} =
               MetadataDocument.fetch(@url, dns: fn _ -> {:ok, [ip]} end),
             "#{inspect(ip)} was treated as public"
    end
  end

  test "addresses next to the blocked ranges are still public" do
    for ip <- [
          {198, 17, 255, 1},
          {198, 20, 0, 1},
          {192, 0, 1, 1},
          {0x2001, 0x4860, 0, 0, 0, 0, 0, 0x8888}
        ] do
      assert {:error, :invalid_document} =
               MetadataDocument.fetch(@url,
                 dns: fn _ -> {:ok, [ip]} end,
                 http: fn _url, _ips ->
                   {:ok,
                    %{status: 200, headers: %{"content-type" => ["application/json"]}, body: "{}"}}
                 end
               )
    end
  end

  test "DNS rebinding to a private address is rejected" do
    assert {:error, :unsafe_destination} =
             MetadataDocument.fetch(@url, dns: fn _ -> {:ok, [{8, 8, 8, 8}, {127, 0, 0, 1}]} end)
  end

  test "HTTP connect URL is pinned to the pre-resolved public IP" do
    assert MetadataDocument.pinned_url(@url, {8, 8, 8, 8}) ==
             "https://8.8.8.8/oauth/client.json"

    ipv6 = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}
    pinned = MetadataDocument.pinned_url(@url, ipv6)
    assert String.starts_with?(pinned, "https://[")
    assert String.contains?(pinned, "]/oauth/client.json")
  end

  test "loopback literal host is rejected before DNS" do
    assert {:error, :unsafe_destination} =
             MetadataDocument.fetch("https://127.0.0.1/client.json")
  end
end
