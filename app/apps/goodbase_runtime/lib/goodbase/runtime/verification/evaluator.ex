defmodule GoodBase.Runtime.Verification.Evaluator do
  @moduledoc """
  Offline v1 verification of decoded, string-keyed run and policy artifacts.

  The caller supplies a UTC clock and handles decoding and publication. Digests
  identify the evidence and ordered checks independently of both clocks.
  """

  alias GoodBase.Runtime.Verification.Evaluator.Check
  alias GoodBase.Runtime.Verification.Evaluator.Evidence
  alias GoodBase.Runtime.Verification.Evaluator.Input
  alias Jason.OrderedObject

  @exits %{"pass" => 0, "fail" => 1, "inconclusive" => 3}

  @doc "Hashes a JSON run projection before the ID and freeze time are attached."
  @spec run_id(map()) :: binary()
  def run_id(run), do: digest("run", Map.drop(run, ~w(run_id frozen_at)))

  @doc "Checks the closed run contract, evidence consistency and digest."
  @spec validate_run(term()) :: :ok | {:error, :invalid_run}
  def validate_run(run) do
    if Input.run?(run) and run["run_id"] == run_id(run), do: :ok, else: {:error, :invalid_run}
  end

  @doc "Evaluates all requirements in policy order, retaining failures and scoped gaps."
  @spec evaluate(:assert | :compare, map() | nil, map(), map(), binary()) ::
          {:ok, map()} | {:error, :invalid_run | :invalid_policy}
  def evaluate(mode, baseline, candidate, policy, evaluated_at) do
    with :ok <- validate_baseline(mode, baseline),
         :ok <- validate_run(candidate),
         true <-
           Input.timestamp?(evaluated_at) and
             Input.policy?(policy, mode, length(candidate["samples"])) do
      evidence = Evidence.prepare(baseline, candidate, policy["checks"])
      rows = Enum.map(policy["checks"], &Check.evaluate(&1, evidence))
      status = verdict(evidence.gate, rows)

      ids = %{
        "evaluator" => "1",
        "mode" => Atom.to_string(mode),
        "policy_id" => digest("policy", policy)
      }

      runs = Enum.map(evidence.sides, fn {_, run} -> run["run_id"] end)

      report =
        Map.merge(ids, %{
          "schema" => "gb.runtime.report.v1",
          "report_id" => digest("report", Map.put(ids, "run_ids", runs)),
          "evaluated_at" => evaluated_at,
          "status" => status,
          "exit_code" => Map.fetch!(@exits, status),
          "workload" => candidate["workload"]["id"],
          "gate" => evidence.gate,
          "baseline" => summary(baseline),
          "candidate" => summary(candidate),
          "checks" => rows,
          "gaps" => Enum.take(evidence.gaps, 32),
          "omitted_gaps" => max(0, length(evidence.gaps) - 32)
        })

      {:ok, report}
    else
      false -> {:error, :invalid_policy}
      error -> error
    end
  end

  defp validate_baseline(:assert, nil), do: :ok
  defp validate_baseline(:compare, baseline), do: validate_run(baseline)
  defp validate_baseline(_, _), do: {:error, :invalid_run}

  defp verdict(gate, rows) do
    statuses = [gate["candidate"] | Enum.map(rows, & &1["status"])]

    cond do
      "fail" in statuses -> "fail"
      "inconclusive" in statuses or gate["baseline"] in ~w(inconclusive fail) -> "inconclusive"
      true -> "pass"
    end
  end

  defp summary(nil), do: nil

  defp summary(run) do
    run
    |> Map.take(~w(run_id runtime_id build_id))
    |> Map.put("observations", Enum.map(run["samples"], & &1["observation_id"]))
  end

  defp digest(domain, data) do
    bytes = ["gb.runtime.", domain, ".v1", 0, Jason.encode_to_iodata!(ordered(data))]
    domain <> "_" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  end

  defp ordered(map) when is_map(map) do
    map
    |> Enum.sort()
    |> Enum.map(fn {key, value} -> {key, ordered(value)} end)
    |> OrderedObject.new()
  end

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(value), do: value
end
