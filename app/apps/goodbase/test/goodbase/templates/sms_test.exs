defmodule GoodBase.Templates.SMSTest do
  use ExUnit.Case, async: true

  alias GoodBase.Templates.SMS

  describe "analyze/1" do
    test "empty message is 0 segments in GSM-7" do
      assert %{encoding: :gsm7, length: 0, segments: 0, per_segment: 160, remaining: 160} =
               SMS.analyze("")
    end

    test "counts standard GSM-7 single and multi-segment boundaries" do
      assert %{encoding: :gsm7, length: 160, segments: 1, per_segment: 160, remaining: 0} =
               SMS.analyze(String.duplicate("a", 160))

      assert %{encoding: :gsm7, length: 161, segments: 2, per_segment: 153, remaining: 145} =
               SMS.analyze(String.duplicate("a", 161))

      assert %{encoding: :gsm7, length: 306, segments: 2, per_segment: 153, remaining: 0} =
               SMS.analyze(String.duplicate("a", 306))

      assert %{encoding: :gsm7, length: 307, segments: 3, per_segment: 153, remaining: 152} =
               SMS.analyze(String.duplicate("a", 307))
    end

    test "counts GSM-7 extended table characters as 2 septets each" do
      result = SMS.analyze("€[5]")
      assert result.encoding == :gsm7
      assert result.length == 7
      assert result.segments == 1
      assert result.remaining == 153

      euros = SMS.analyze(String.duplicate("€", 81))
      assert euros.encoding == :gsm7
      assert euros.length == 162
      assert euros.segments == 2
    end

    test "switches to UCS-2 for emoji or non-GSM characters" do
      result = SMS.analyze("Hi Ada 👋")
      assert result.encoding == :ucs2
      assert result.per_segment == 70
      assert result.segments == 1

      assert %{encoding: :ucs2, length: 70, segments: 1, per_segment: 70, remaining: 0} =
               SMS.analyze(String.duplicate("你", 70))

      assert %{encoding: :ucs2, length: 71, segments: 2, per_segment: 67, remaining: 63} =
               SMS.analyze(String.duplicate("你", 71))
    end
  end
end
