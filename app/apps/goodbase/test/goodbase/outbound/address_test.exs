defmodule GoodBase.Outbound.AddressTest do
  use ExUnit.Case, async: true

  alias GoodBase.Outbound.Address

  @refused [
    {0, 0, 0, 0},
    {10, 1, 2, 3},
    {100, 64, 0, 1},
    {127, 0, 0, 1},
    {169, 254, 169, 254},
    {172, 16, 0, 1},
    {172, 31, 255, 255},
    {192, 0, 0, 170},
    {192, 0, 2, 1},
    {192, 168, 1, 1},
    {198, 18, 0, 1},
    {198, 51, 100, 1},
    {203, 0, 113, 1},
    {224, 0, 0, 1},
    {255, 255, 255, 255},
    {0, 0, 0, 0, 0, 0, 0, 0},
    {0, 0, 0, 0, 0, 0, 0, 1},
    {0, 1, 0, 0, 0, 0, 0, 1},
    {0xFC00, 0, 0, 0, 0, 0, 0, 1},
    {0xFE80, 0, 0, 0, 0, 0, 0, 1},
    {0xFF02, 0, 0, 0, 0, 0, 0, 1},
    {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 1},
    {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
    {0x2002, 0x0808, 0x0808, 0, 0, 0, 0, 1},
    {0x64, 0xFF9B, 0, 0, 0, 0, 0x0808, 0x0808}
  ]

  # The last address of each refused range that @refused only opens.
  @refused_range_ends [
    {0, 255, 255, 255},
    {10, 255, 255, 255},
    {100, 127, 255, 255},
    {127, 255, 255, 255},
    {169, 254, 255, 255},
    {192, 0, 0, 255},
    {192, 0, 2, 255},
    {192, 168, 255, 255},
    {198, 19, 255, 255},
    {198, 51, 100, 255},
    {203, 0, 113, 255},
    {0, 0, 0, 0, 0, 0, 0x0808, 0x0808},
    {0xFDFF, 0xFFFF, 0, 0, 0, 0, 0, 1},
    {0xFEBF, 0xFFFF, 0, 0, 0, 0, 0, 1},
    {0xFFFF, 0, 0, 0, 0, 0, 0, 1},
    {0x2002, 0xFFFF, 0xFFFF, 0, 0, 0, 0, 1}
  ]

  @public [
    {8, 8, 8, 8},
    {100, 128, 0, 1},
    {172, 32, 0, 1},
    {192, 0, 1, 1},
    {198, 17, 255, 1},
    {198, 20, 0, 1},
    {0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111},
    {0, 0, 0, 0, 0, 0xFFFF, 0x0808, 0x0808}
  ]

  test "refuses internal, reserved and IPv4-embedding addresses" do
    for ip <- @refused ++ @refused_range_ends do
      refute Address.public?(ip), "#{inspect(ip)} was treated as public"
    end
  end

  test "accepts public addresses, including those next to the refused ranges" do
    for ip <- @public do
      assert Address.public?(ip), "#{inspect(ip)} was refused"
    end
  end

  test "refuses a value that is not an IP address" do
    for value <- [nil, "8.8.8.8", {8, 8, 8}, {8, 8, 8, 256}] do
      refute Address.public?(value)
    end
  end

  test "nat64: :embedded judges the IPv4 address inside" do
    assert Address.public?({0x64, 0xFF9B, 0, 0, 0, 0, 0x0808, 0x0808}, nat64: :embedded)
    refute Address.public?({0x64, 0xFF9B, 0, 0, 0, 0, 0xA9FE, 0xA9FE}, nat64: :embedded)
  end

  test "nat64: :embedded changes nothing outside the NAT64 prefix" do
    nat64 = {0x64, 0xFF9B, 0, 0, 0, 0, 0x0808, 0x0808}

    for ip <- (@refused -- [nat64]) ++ @refused_range_ends do
      refute Address.public?(ip, nat64: :embedded), "#{inspect(ip)} was treated as public"
    end
  end

  test "resolves a host to its addresses, IPv4 first and without duplicates" do
    assert {:ok, addresses} = Address.resolve("localhost")
    assert addresses == Enum.uniq(addresses)
    assert addresses == Enum.sort_by(addresses, &tuple_size/1)
    assert Enum.any?(addresses, &(&1 in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]))
  end

  test "reports a host with no addresses" do
    assert Address.resolve("nowhere.invalid") == {:error, :nxdomain}
  end
end
