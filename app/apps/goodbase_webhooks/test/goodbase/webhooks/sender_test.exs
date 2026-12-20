defmodule GoodBase.Webhooks.SenderTest do
  use ExUnit.Case, async: false

  alias GoodBase.TestEnv
  alias GoodBase.Webhooks.{Endpoint, Event, Sender}

  setup do
    config = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks, [])

    TestEnv.put_env_on_exit(
      :goodbase_webhooks,
      GoodBase.Webhooks,
      Keyword.put(config, :allow_hosts, ["127.0.0.1", "::1"])
    )
  end

  for {label, family, ip, host} <- [
        {"IPv4", :inet, {127, 0, 0, 1}, "127.0.0.1"},
        {"IPv6", :inet6, {0, 0, 0, 0, 0, 0, 0, 1}, "[::1]"}
      ] do
    test "delivers over #{label} with the URL's own host and port in the Host header" do
      {listener, port} = listen(unquote(family), unquote(Macro.escape(ip)))
      authority = "#{unquote(host)}:#{port}"

      result = Sender.send(endpoint("http://#{authority}/hook"), event())

      assert %{status_code: 200, error: nil, response_body: "ok"} = result
      assert_receive {:request, ^listener, request}
      assert "host: #{authority}" in String.split(request, "\r\n")
    end
  end

  test "asks for an uncompressed body and stores it undecoded" do
    {_listener, port} = listen(:inet, {127, 0, 0, 1}, ~s({"a":1}), "application/json")

    result = Sender.send(endpoint("http://127.0.0.1:#{port}/hook"), event())

    assert %{status_code: 200, response_body: ~s({"a":1})} = result
    assert_receive {:request, _listener, request}
    refute request =~ "accept-encoding"
    assert length(Regex.scan(~r/^host: /m, request)) == 1
    assert request =~ "content-type: application/json"
    assert request =~ "webhook-id: evt_1"
  end

  defp endpoint(url), do: %Endpoint{url: url, secret: "whsec_" <> Base.encode64("secret")}
  defp event, do: %Event{id: "evt_1", body: "{}"}

  # Answers one request and reports its head to the test.
  defp listen(family, ip, body \\ "ok", type \\ "text/plain") do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, family, ip: ip, active: false])
    {:ok, port} = :inet.port(listener)
    test = self()

    start_supervised!(
      {Task,
       fn ->
         with {:ok, socket} <- :gen_tcp.accept(listener),
              {:ok, request} <- :gen_tcp.recv(socket, 0) do
           send(test, {:request, listener, request})

           :gen_tcp.send(
             socket,
             "HTTP/1.1 200 OK\r\ncontent-type: #{type}\r\n" <>
               "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
           )
         end
       end}
    )

    {listener, port}
  end
end
