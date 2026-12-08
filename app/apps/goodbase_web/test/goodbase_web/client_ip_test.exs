defmodule GoodBaseWeb.ClientIPTest do
  use ExUnit.Case, async: false

  alias GoodBaseWeb.ClientIP

  setup do
    previous = Application.get_env(:goodbase_web, ClientIP)
    on_exit(fn -> restore(previous) end)
    :ok
  end

  defp restore(nil), do: Application.delete_env(:goodbase_web, ClientIP)
  defp restore(value), do: Application.put_env(:goodbase_web, ClientIP, value)

  defp conn_from(peer, headers) do
    Enum.reduce(headers, %{Plug.Test.conn(:get, "/") | remote_ip: peer}, fn {k, v}, conn ->
      Plug.Conn.put_req_header(conn, k, v)
    end)
  end

  test "a public peer's forwarded headers are ignored" do
    conn = conn_from({8, 8, 8, 8}, [{"x-forwarded-for", "1.2.3.4"}, {"fly-client-ip", "5.6.7.8"}])

    assert ClientIP.resolve(conn) == {8, 8, 8, 8}
  end

  test "a trusted peer's x-forwarded-for is walked from the right, skipping trusted hops" do
    conn = conn_from({10, 0, 0, 1}, [{"x-forwarded-for", "9.9.9.9, 1.2.3.4, 192.168.1.5"}])

    assert ClientIP.resolve(conn) == {1, 2, 3, 4}
  end

  test "a trusted peer without forwarded headers resolves to the peer" do
    assert ClientIP.resolve(conn_from({127, 0, 0, 1}, [])) == {127, 0, 0, 1}
  end

  test "with only x-forwarded-for configured, the other headers are ignored" do
    Application.put_env(:goodbase_web, ClientIP, headers: ["x-forwarded-for"])

    ignored = [
      {"x-real-ip", "6.6.6.6"},
      {"fly-client-ip", "7.7.7.7"},
      {"cf-connecting-ip", "8.8.4.4"}
    ]

    assert ClientIP.resolve(conn_from({10, 0, 0, 1}, ignored)) == {10, 0, 0, 1}

    conn = conn_from({10, 0, 0, 1}, [{"x-forwarded-for", "1.2.3.4"} | ignored])
    assert ClientIP.resolve(conn) == {1, 2, 3, 4}
  end

  test "to_string renders an address" do
    assert ClientIP.to_string({1, 2, 3, 4}) == "1.2.3.4"
  end
end
