defmodule GoodBase.Webhooks.UrlGuardTest do
  use ExUnit.Case, async: true

  alias GoodBase.Webhooks.UrlGuard

  defp check(url, opts \\ []) do
    UrlGuard.check(url, Keyword.merge([allow_hosts: [], resolver: &public_resolver/1], opts))
  end

  defp public_resolver("hooks.example.com"), do: {:ok, [{93, 184, 215, 14}]}
  defp public_resolver(_host), do: {:error, :nxdomain}

  test "refuses each kind of internal address" do
    for url <- [
          "https://127.0.0.1",
          "https://127.8.9.10/x",
          "https://10.1.2.3",
          "https://172.16.0.1",
          "https://172.31.255.255",
          "https://192.168.1.1",
          "https://169.254.169.254/latest/meta-data",
          "https://100.64.0.1",
          "https://0.0.0.0",
          "https://224.0.0.1",
          "https://255.255.255.255",
          "https://[::1]",
          "https://[::]",
          "https://[fe80::1]",
          "https://[fc00::1]",
          "https://[fd12:3456::1]",
          "https://[ff02::1]",
          "https://[::ffff:10.0.0.1]",
          "https://[::ffff:127.0.0.1]",
          "https://[64:ff9b::a9fe:a9fe]",
          "https://[2001:db8::1]"
        ] do
      assert check(url) == {:error, :address_not_allowed}, url
    end
  end

  test "refuses a 6to4 address, even around a public IPv4 address" do
    assert check("https://[2002:808:808::1]") == {:error, :address_not_allowed}
  end

  test "refuses all of 0::/16" do
    assert check("https://[0:1::1]") == {:error, :address_not_allowed}
  end

  test "accepts a host that also resolves to the NAT64 form of its public address" do
    nat64 = {0x64, 0xFF9B, 0, 0, 0, 0, 0x0808, 0x0808}

    assert {:ok, %{address: {8, 8, 8, 8}}} =
             check("https://dns64.example.com",
               resolver: fn _ -> {:ok, [nat64, {8, 8, 8, 8}]} end
             )

    assert {:ok, %{address: ^nat64}} =
             check("https://dns64.example.com", resolver: fn _ -> {:ok, [nat64]} end)
  end

  test "accepts public addresses next to the private ranges" do
    for url <- [
          "https://93.184.215.14",
          "https://172.32.0.1",
          "https://100.128.0.1",
          "https://192.169.0.1",
          "https://[2606:4700::1111]",
          "https://[::ffff:93.184.215.14]"
        ] do
      assert {:ok, _} = check(url), url
    end
  end

  test "resolves a host and returns the address it approved" do
    assert {:ok, %{address: {93, 184, 215, 14}, uri: %URI{host: "hooks.example.com"}}} =
             check("https://hooks.example.com/in")
  end

  test "refuses a host when any of its addresses is private" do
    resolver = fn _ -> {:ok, [{93, 184, 215, 14}, {10, 0, 0, 1}]} end

    assert check("https://mixed.example.com", resolver: resolver) ==
             {:error, :address_not_allowed}
  end

  test "refuses a host that does not resolve" do
    assert check("https://nowhere.example.com") == {:error, :unresolvable}
  end

  test "refuses plain http, userinfo, junk and long URLs" do
    assert check("http://hooks.example.com") == {:error, :scheme}
    assert check("ftp://hooks.example.com") == {:error, :scheme}
    assert check("https://u:p@hooks.example.com") == {:error, :userinfo}
    assert check("not a url") == {:error, :invalid}
    assert check("https://") == {:error, :invalid}
    long = "https://hooks.example.com/" <> String.duplicate("a", 2048)
    assert check(long) == {:error, :too_long}
  end

  test "allow_hosts permits http and skips the address check" do
    resolver = fn "localhost" -> {:ok, [{127, 0, 0, 1}]} end

    assert {:ok, %{address: {127, 0, 0, 1}}} =
             check("http://localhost:4001/hook", allow_hosts: ["localhost"], resolver: resolver)

    assert check("http://localhost:4001/hook", resolver: resolver) == {:error, :scheme}

    assert check("https://localhost:4001/hook", resolver: resolver) ==
             {:error, :address_not_allowed}
  end

  test "reads allow_hosts from config by default" do
    # test.exs allows localhost and 127.0.0.1.
    assert {:ok, _} = UrlGuard.check("http://127.0.0.1:4001")
  end
end
