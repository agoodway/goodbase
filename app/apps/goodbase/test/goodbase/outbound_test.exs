defmodule GoodBase.OutboundTest do
  use ExUnit.Case, async: true

  alias GoodBase.Outbound

  @ipv6 {0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111}
  @response "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"

  defp options(url, ip, opts \\ []), do: Outbound.request_options(URI.new!(url), ip, opts)

  defp host_headers(options), do: for({"host", value} <- options[:headers], do: value)

  test "connects to the address and keeps the URL's own name, port, path and query" do
    options = options("https://hooks.example.com:8443/in?a=1", {8, 8, 8, 8})

    assert %URI{scheme: "https", host: "8.8.8.8", port: 8443, path: "/in", query: "a=1"} =
             options[:url]

    assert host_headers(options) == ["hooks.example.com:8443"]
    assert options[:connect_options][:hostname] == "hooks.example.com"
    assert options[:retry] == false
    assert options[:redirect] == false
  end

  test "leaves a default port out of the host header" do
    assert host_headers(options("https://hooks.example.com/in", {8, 8, 8, 8})) ==
             ["hooks.example.com"]

    assert host_headers(options("http://hooks.example.com:80/in", {8, 8, 8, 8})) ==
             ["hooks.example.com"]
  end

  test "an IPv6 address is the URL's host without brackets" do
    assert %URI{host: "2606:4700::1111"} = options("https://hooks.example.com/", @ipv6)[:url]
  end

  test "an IPv6 literal in the URL is bracketed in the host header" do
    assert host_headers(options("https://[2606:4700::1111]/", @ipv6)) == ["[2606:4700::1111]"]

    assert host_headers(options("https://[2606:4700::1111]:8443/", @ipv6)) ==
             ["[2606:4700::1111]:8443"]
  end

  test "a caller's host header cannot replace the computed one" do
    options =
      options("https://hooks.example.com/", {8, 8, 8, 8},
        headers: [{"Host", "evil.example"}, {:host, "evil.example"}, {"accept", "text/plain"}]
      )

    assert Enum.sort(options[:headers]) == [
             {"accept", "text/plain"},
             {"host", "hooks.example.com"}
           ]
  end

  test "passes on the connect timeout and transport options" do
    defaults = options("https://hooks.example.com/", {8, 8, 8, 8})[:connect_options]
    assert defaults[:timeout] == 5_000
    refute Keyword.has_key?(defaults, :transport_opts)

    given =
      options("https://hooks.example.com/", {8, 8, 8, 8},
        connect_timeout: 100,
        transport_opts: [verify: :verify_peer]
      )[:connect_options]

    assert given[:timeout] == 100
    assert given[:transport_opts] == [verify: :verify_peer]
  end

  for {label, family, ip} <- [
        {"IPv4", :inet, {127, 0, 0, 1}},
        {"IPv6", :inet6, {0, 0, 0, 0, 0, 0, 0, 1}}
      ] do
    test "a request over #{label} arrives with the URL's host in the Host header" do
      ip = unquote(Macro.escape(ip))
      port = listen(unquote(family), ip)

      # The name does not resolve, so only the pinned address can answer.
      options = options("http://hooks.invalid:#{port}/in?a=1", ip)

      assert {:ok, %Req.Response{status: 200, body: "ok"}} = Req.request(options)
      assert_receive {:request, request}
      assert ["GET /in?a=1 HTTP/1.1" | headers] = String.split(request, "\r\n")
      assert "host: hooks.invalid:#{port}" in headers
    end
  end

  describe "TLS to a pinned address" do
    @describetag :capture_log

    test "connects when the certificate names the URL's host, which is also the SNI" do
      {port, cacerts} = listen_tls("hooks.invalid")

      assert {:ok, %Req.Response{status: 200, body: "ok"}} =
               Req.request(tls_options("hooks.invalid", port, cacerts))

      assert_receive {:sni, ~c"hooks.invalid"}
    end

    test "refuses a certificate for another host" do
      {port, cacerts} = listen_tls("other.invalid")

      # The alert's name varies by OTP release, so the message identifies the cause.
      assert {:error, %Req.TransportError{reason: {:tls_alert, {_alert, message}}}} =
               Req.request(tls_options("hooks.invalid", port, cacerts))

      assert to_string(message) =~ "hostname_check_failed"
    end
  end

  defp tls_options(host, port, cacerts) do
    options("https://#{host}:#{port}/", {127, 0, 0, 1},
      transport_opts: [verify: :verify_peer, cacerts: cacerts]
    )
  end

  # Answers one TLS request with a certificate for `name` and reports the SNI.
  # Returns the port and the test CA that signed the certificate.
  defp listen_tls(name) do
    subject_alt_name = {:Extension, {2, 5, 29, 17}, false, [dNSName: String.to_charlist(name)]}

    # The defaults sign with SHA-1, which TLS refuses.
    cert = [digest: :sha256, key: {:namedCurve, :secp256r1}]

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: cert,
          intermediates: [],
          peer: [{:extensions, [subject_alt_name]} | cert]
        },
        client_chain: %{root: cert, intermediates: [], peer: cert}
      })

    {:ok, listener} = :ssl.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false] ++ server)
    {:ok, {_ip, port}} = :ssl.sockname(listener)
    test = self()

    start_supervised!(
      {Task,
       fn ->
         with {:ok, accepted} <- :ssl.transport_accept(listener),
              {:ok, socket} <- :ssl.handshake(accepted),
              {:ok, _request} <- :ssl.recv(socket, 0) do
           {:ok, [sni_hostname: sni]} = :ssl.connection_information(socket, [:sni_hostname])
           send(test, {:sni, sni})
           :ssl.send(socket, @response)
         end
       end}
    )

    {port, client[:cacerts]}
  end

  # Answers one request and reports its head to the test.
  defp listen(family, ip) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, family, ip: ip, active: false])
    {:ok, port} = :inet.port(listener)
    test = self()

    start_supervised!(
      {Task,
       fn ->
         with {:ok, socket} <- :gen_tcp.accept(listener),
              {:ok, request} <- :gen_tcp.recv(socket, 0) do
           send(test, {:request, request})

           :gen_tcp.send(socket, @response)
         end
       end}
    )

    port
  end
end
