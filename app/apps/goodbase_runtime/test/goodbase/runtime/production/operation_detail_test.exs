defmodule GoodBase.Runtime.Production.OperationDetailTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Production.OperationDetail

  @summary %{
    "status" => "complete",
    "name" => "members.invite",
    "revision" => 1,
    "build_id" => "Release-1.0+CI:7@x",
    "outcome" => "success",
    "duration_us" => 43,
    "completed_at" => "2026-12-24T17:53:12.123456Z"
  }

  test "outcomes are the public API enum: core outcomes, then exception" do
    assert OperationDetail.outcomes() ==
             ~w(success accepted invalid rejected cancelled failed unknown exception)
  end

  test "only complete summaries can carry measurements and only within rounding tolerance" do
    for outcome <- ~w(success invalid failed rejected unknown exception) do
      assert OperationDetail.valid?(%{@summary | "outcome" => outcome}, 42)
    end

    refute OperationDetail.valid?(@summary, 41)
    refute OperationDetail.valid?(@summary, nil)

    for status <- ~w(incomplete ambiguous) do
      assert OperationDetail.valid?(%{"status" => status}, 0)
      refute OperationDetail.valid?(%{@summary | "status" => status}, 43)
    end

    for {key, values} <- [
          {"name",
           ["", "Members.add", "members..add", ".members", String.duplicate("n", 81), nil]},
          {"revision", [0, -1, 1.0, "1", 2_147_483_648]},
          {"duration_us", [-1, 1.5, "1"]},
          {"outcome", ["surprise", :success]},
          {"completed_at", ["2026-02-30T00:00:00.000000Z", "2026-12-24T17:53:12Z"]},
          {"build_id", ["unknown", "", "build/1", <<255>>, String.duplicate("a", 129)]},
          {"email", ["private@example.com"]}
        ],
        value <- values do
      refute OperationDetail.valid?(Map.put(@summary, key, value), 43)
    end
  end

  test "the maximum label fits and the charge includes the JSON field and separator" do
    base = %{"events" => []}

    for {name, revision, build, outcome, duration} <- [
          {"a", 1, "x", "failed", 0},
          {"orders.checkout", 12, "x", "failed", 7},
          {String.duplicate("n", 80), 2_147_483_647, String.duplicate("A", 128), "exception",
           86_400_000_001}
        ] do
      invite = %{
        @summary
        | "name" => name,
          "revision" => revision,
          "build_id" => build,
          "outcome" => outcome,
          "duration_us" => duration
      }

      assert OperationDetail.valid?(invite, 86_400_000_000)
      encoded = Jason.encode!(Map.put(base, "operation", invite))
      assert OperationDetail.bytes(invite) == byte_size(encoded) - byte_size(Jason.encode!(base))
      assert OperationDetail.bytes(invite) <= 512
    end

    assert OperationDetail.bytes(nil) == 0
  end
end
