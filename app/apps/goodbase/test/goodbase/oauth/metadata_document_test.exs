defmodule GoodBase.Oauth.MetadataDocumentTest do
  use ExUnit.Case, async: false

  @moduletag :mcp
  @moduletag :oauth

  alias GoodBase.Oauth.MetadataDocument

  defmodule LoopbackAdapter do
    @moduledoc false

    # Runs in the test process, which holds the `%{ip => port}` map.
    def run(request) do
      ip = request.url.host
      port = __MODULE__ |> Process.get() |> Map.fetch!(ip)
      send(self(), {:dialed, ip})

      connect_options = Keyword.delete(request.options.connect_options, :transport_opts)

      %{request | url: %{request.url | scheme: "http", host: "127.0.0.1", port: port}}
      |> Req.merge(connect_options: connect_options)
      |> Req.Finch.run()
    end
  end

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

  test "documentation addresses are rejected" do
    for ip <- [
          {192, 0, 2, 1},
          {198, 51, 100, 1},
          {203, 0, 113, 1},
          {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}
        ] do
      assert {:error, :unsafe_destination} =
               MetadataDocument.fetch(@url,
                 dns: fn _ -> {:ok, [ip]} end,
                 http: fn _url, _ips -> flunk("#{inspect(ip)} was treated as public") end
               )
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

  test "an unreachable IPv6 address is a failed fetch, not a crash" do
    oauth = Application.fetch_env!(:goodbase, GoodBase.Oauth)

    GoodBase.TestEnv.put_env_on_exit(
      :goodbase,
      GoodBase.Oauth,
      Keyword.put(oauth, :cimd_timeout_ms, 100)
    )

    # 100::/64 is the discard-only block, so nothing answers.
    assert {:error, :fetch_failed} =
             MetadataDocument.fetch(@url,
               dns: fn _ -> {:ok, [{0x100, 0, 0, 0, 0, 0, 0, 1}]} end
             )
  end

  describe "the pinned fetch" do
    test "refuses a redirect without trying another address" do
      route(%{
        "1.1.1.1" => answer("302 Found", "location: https://other.example/\r\n", ""),
        "8.8.8.8" => answer("200 OK", "", document())
      })

      assert {:error, :redirect_forbidden} = fetch_from([{1, 1, 1, 1}, {8, 8, 8, 8}])
      assert_received {:dialed, "1.1.1.1"}
      refute_received {:dialed, _other}
    end

    test "tries the next address after a refused connection or an error status" do
      route(%{
        "1.1.1.1" => closed_port(),
        "1.0.0.1" => answer("500 Internal Server Error", "", ""),
        "8.8.8.8" => answer("200 OK", "", document())
      })

      assert {:ok, %{"client_id" => @url}} =
               fetch_from([{1, 1, 1, 1}, {1, 0, 0, 1}, {8, 8, 8, 8}])

      for ip <- ["1.1.1.1", "1.0.0.1", "8.8.8.8"], do: assert_received({:dialed, ^ip})
    end

    defp document do
      Jason.encode!(%{"client_id" => @url, "redirect_uris" => ["http://127.0.0.1/callback"]})
    end

    defp fetch_from(ips), do: MetadataDocument.fetch(@url, dns: fn _ -> {:ok, ips} end)

    # The address check refuses loopback, so the fetch gets public addresses
    # and Req's adapter sends each one to its local port, over plain HTTP.
    defp route(ports) do
      Process.put(LoopbackAdapter, ports)
      GoodBase.TestEnv.put_env_on_exit(:req, :default_options, adapter: LoopbackAdapter)
    end

    defp answer(status, headers, body) do
      listen(fn socket ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 #{status}\r\ncontent-type: application/json\r\n#{headers}" <>
            "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"
        )
      end)
    end

    defp listen(respond) do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      {:ok, port} = :inet.port(listener)

      start_supervised!(
        {Task,
         fn ->
           with {:ok, socket} <- :gen_tcp.accept(listener),
                {:ok, _request} <- :gen_tcp.recv(socket, 0),
                do: respond.(socket)
         end},
        id: port
      )

      port
    end

    defp closed_port do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      :ok = :gen_tcp.close(listener)
      port
    end
  end

  test "loopback literal host is rejected before DNS" do
    assert {:error, :unsafe_destination} =
             MetadataDocument.fetch("https://127.0.0.1/client.json")
  end
end
