defmodule GoodBase.Runtime.Verification.OfflineTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Verification.Artifacts.Helper

  @fixtures Path.expand("../../../fixtures/facts", __DIR__)

  test "a frozen trial can be evaluated and compared without the observation store" do
    original = fixture("save.run")
    trial = Map.merge(fixture("save.facts"), Map.take(original, ~w(environment build_id)))

    run =
      call(%{
        "mode" => "freeze",
        "manifest" => raw("save.manifest"),
        "trials" => [Jason.encode!(trial)]
      })

    assert run["run_id"] == original["run_id"]
    bytes = Jason.encode!(run)
    report = call(%{"mode" => "assert", "run" => bytes, "policy" => raw("save.policy")})
    assert report["report_id"] == fixture("save.report")["report_id"]
    assert report["status"] == "pass"

    comparison =
      call(%{
        "mode" => "compare",
        "baseline" => bytes,
        "candidate" => raw("candidate.run"),
        "policy" => raw("compare.policy")
      })

    assert comparison["checks"] == fixture("compare.report")["checks"]
    assert comparison["status"] == "pass"
  end

  test "a failed oracle and missing evidence survive serialization" do
    report =
      call(%{
        "mode" => "assert",
        "run" => raw("failed_with_loss.run"),
        "policy" => raw("save.policy")
      })

    assert report["exit_code"] == 1
    assert report["gaps"] == fixture("failed_with_loss.report")["gaps"]
    assert Enum.any?(report["checks"], &(&1["status"] == "inconclusive"))
  end

  defp raw(name), do: File.read!(Path.join(@fixtures, name <> ".json"))
  defp fixture(name), do: Jason.decode!(raw(name))

  defp call(request) do
    assert %{"ok" => true, "data" => result} =
             request |> Jason.encode!() |> Helper.reply() |> Jason.decode!()

    result
  end
end
