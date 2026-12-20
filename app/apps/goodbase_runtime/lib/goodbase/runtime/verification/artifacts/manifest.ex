defmodule GoodBase.Runtime.Verification.Artifacts.Manifest do
  @moduledoc "Closed workload and ordered driver sample contract for a local freeze."

  @labels ~w(id driver fixture action oracle profile)
  @keys @labels ++ ~w(version root warmups trials concurrency)

  @doc "Checks the declared plan and the identities of all measured observations."
  @spec valid?(term()) :: boolean()
  def valid?(
        %{"schema" => "gb.runtime.manifest.v1", "workload" => workload, "samples" => samples} =
          manifest
      )
      when map_size(manifest) == 3 and is_list(samples) do
    workload?(workload) and length(samples) == workload["trials"] and
      Enum.all?(samples, &sample?/1) and distinct_observations?(samples)
  end

  def valid?(_), do: false

  defp workload?(
         %{"root" => %{"event" => event, "view" => view} = root, "concurrency" => 1} = plan
       )
       when map_size(root) == 2 and map_size(plan) == length(@keys) do
    plan["version"] in 1..9_007_199_254_740_991 and plan["warmups"] in 0..10 and
      plan["trials"] in 1..10 and label?(event) and label?(view) and
      Enum.all?(@labels, &label?(plan[&1]))
  end

  defp workload?(_), do: false

  defp label?(s), do: is_binary(s) and Regex.match?(~r/\A[a-zA-Z0-9_.-]{1,64}\z/, s)

  defp sample?(%{"observation_id" => nil, "outcome" => "unknown"} = sample),
    do: map_size(sample) == 2

  defp sample?(%{"observation_id" => id, "outcome" => outcome} = sample)
       when map_size(sample) == 2 and is_binary(id) and outcome in ~w(ok failed unknown),
       do: Regex.match?(~r/\Aobs_[0-9a-f]{32}_[0-9a-f]{32}\z/, id)

  defp sample?(_), do: false

  defp distinct_observations?(samples) do
    ids = for %{"observation_id" => id} <- samples, id != nil, do: id
    ids == Enum.uniq(ids) and length(Enum.uniq_by(ids, &binary_part(&1, 4, 32))) <= 1
  end
end
