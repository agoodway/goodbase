defmodule GoodBaseWeb.FormatTest do
  use ExUnit.Case, async: true

  alias GoodBaseWeb.Format

  describe "timestamp/2" do
    test "formats DateTime and NaiveDateTime as UTC minutes" do
      assert Format.timestamp(~U[2026-12-19 13:05:59Z]) == "2026-12-19 13:05 UTC"
      assert Format.timestamp(~N[2026-12-19 13:05:59]) == "2026-12-19 13:05 UTC"
    end

    test "returns the empty text for nil" do
      assert Format.timestamp(nil) == "—"
      assert Format.timestamp(nil, empty: "Never") == "Never"
    end
  end

  describe "bytes/2" do
    test "uses 1024 steps by default" do
      assert Format.bytes(0) == "0 B"
      assert Format.bytes(1_023) == "1023 B"
      assert Format.bytes(1_024) == "1.0 KB"
      assert Format.bytes(1_572_864) == "1.5 MB"
      assert Format.bytes(1_073_741_823) == "1024.0 MB"
      assert Format.bytes(2_147_483_648) == "2.0 GB"
      assert Format.bytes(1_610_612_736) == "1.5 GB"
    end

    test "uses 1000 steps with base: 1_000" do
      assert Format.bytes(999, base: 1_000) == "999 B"
      assert Format.bytes(1_500, base: 1_000) == "1.5 KB"
      assert Format.bytes(2_500_000, base: 1_000) == "2.5 MB"
      assert Format.bytes(1_234_567_890, base: 1_000) == "1.23 GB"
    end

    test "returns the empty text for anything that is not a size" do
      assert Format.bytes(nil) == "—"
      assert Format.bytes(nil, empty: "") == ""
      assert Format.bytes(-1, empty: "") == ""
      assert Format.bytes("12") == "—"
    end
  end
end
