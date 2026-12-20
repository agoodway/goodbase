defmodule GoodBase.TimeZoneTest do
  use ExUnit.Case, async: true

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.TimeZone

  describe "all/0 and options/2" do
    test "includes Etc/UTC first followed by canonical IANA zones" do
      zones = TimeZone.all()
      assert hd(zones) == "Etc/UTC"
      assert "America/New_York" in zones
      assert "Asia/Tokyo" in zones
      assert "Europe/Paris" in zones
      assert length(zones) > 200
    end

    test "options/2 formats labels with UTC offsets and prepends valid extra zones" do
      # January 15: New York is EST (UTC-05:00), Kolkata is IST (UTC+05:30).
      winter = ~U[2026-01-15 12:00:00Z]
      opts = TimeZone.options(["US/Eastern", "Mars/Olympus", nil], winter)

      assert {"US/Eastern (UTC-05:00)", "US/Eastern"} == hd(opts)
      assert {"America/New_York (UTC-05:00)", "America/New_York"} in opts
      assert {"Asia/Kolkata (UTC+05:30)", "Asia/Kolkata"} in opts
      assert {"Etc/UTC (UTC+00:00)", "Etc/UTC"} in opts
      refute Enum.any?(opts, fn {_, v} -> v == "Mars/Olympus" end)
    end

    test "offset_label/2 reflects daylight saving time" do
      assert TimeZone.offset_label("America/New_York", ~U[2026-01-15 12:00:00Z]) == "UTC-05:00"
      assert TimeZone.offset_label("America/New_York", ~U[2026-07-15 12:00:00Z]) == "UTC-04:00"
      assert TimeZone.offset_label("Asia/Kolkata", ~U[2026-01-15 12:00:00Z]) == "UTC+05:30"
    end
  end

  describe "normalize_browser/1" do
    test "maps UTC to Etc/UTC, accepts valid zones, and rejects invalid ones" do
      assert TimeZone.normalize_browser("UTC") == "Etc/UTC"
      assert TimeZone.normalize_browser("America/New_York") == "America/New_York"
      assert TimeZone.normalize_browser("Mars/Olympus") == nil
      assert TimeZone.normalize_browser("") == nil
      assert TimeZone.normalize_browser(nil) == nil
    end
  end

  describe "effective/1, effective/2, and effective_source/1" do
    test "prefers user time zone over account time zone, falling back to Etc/UTC" do
      account = %Account{time_zone: "America/Chicago"}
      user_default = %User{time_zone: nil}
      user_override = %User{time_zone: "Europe/Berlin"}

      assert TimeZone.effective(%Scope{user: user_override, account: account}) == "Europe/Berlin"
      assert TimeZone.effective(%Scope{user: user_default, account: account}) == "America/Chicago"
      assert TimeZone.effective(%Scope{user: user_default, account: nil}) == "Etc/UTC"
      assert TimeZone.effective(nil) == "Etc/UTC"

      assert TimeZone.effective_source(%Scope{user: user_override, account: account}) ==
               {"Europe/Berlin", :user}

      assert TimeZone.effective_source(%Scope{user: user_default, account: account}) ==
               {"America/Chicago", :account}

      assert TimeZone.effective_source(%Scope{user: user_default, account: nil}) ==
               {"Etc/UTC", :default}
    end
  end

  describe "shift/2" do
    test "shifts DateTime and NaiveDateTime into the target zone or scope" do
      scope = %Scope{user: %User{time_zone: "America/New_York"}, account: nil}
      shifted = TimeZone.shift(~U[2026-01-15 15:30:00Z], scope)
      assert shifted.hour == 10
      assert shifted.minute == 30
      assert shifted.time_zone == "America/New_York"

      naive_shifted = TimeZone.shift(~N[2026-01-15 15:30:00], "Asia/Tokyo")
      assert naive_shifted.day == 16
      assert naive_shifted.hour == 0
      assert naive_shifted.minute == 30
    end
  end
end
