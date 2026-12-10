defmodule GoodBase.Issues.CloudIPBlocker.Distributor do
  @moduledoc """
  Broadcasts a prebuilt cloud IP `Iptrie` to connected Erlang cluster nodes via
  `:erpc.call/5` and reports per-node distribution failures as GoodIssues Cloud
  incidents.
  """

  require Logger

  alias GoodBase.Issues.CloudIPBlocker.Store
  alias GoodBase.Issues.Config, as: IssuesConfig
  alias GoodBase.Issues.IncidentReporter

  @erpc_timeout 15_000

  @doc """
  Broadcasts `trie` concurrently to all connected nodes (`Node.list/0`).

  Returns `{succeeded_count, failed_nodes}`.
  """
  @spec broadcast(Iptrie.t()) :: {non_neg_integer(), [node()]}
  def broadcast(trie) do
    case Node.list() do
      [] ->
        {0, []}

      nodes ->
        nodes
        |> Task.async_stream(&distribute_to_node(&1, trie),
          timeout: @erpc_timeout + 5_000,
          ordered: false
        )
        |> summarize_results()
    end
  end

  defp distribute_to_node(target_node, trie) do
    :erpc.call(target_node, Store, :put, [trie], @erpc_timeout)
    {:ok, target_node}
  catch
    kind, reason ->
      Logger.warning(
        "GoodBase.Issues.CloudIPBlocker.Distributor: Failed to distribute trie to #{target_node}: " <>
          "#{inspect(kind)} #{inspect(reason)}"
      )

      report_distribution_failure(target_node, {kind, reason})
      {:error, target_node}
  end

  defp summarize_results(stream) do
    Enum.reduce(stream, {0, []}, fn
      {:ok, {:ok, _node}}, {ok, failed} -> {ok + 1, failed}
      {:ok, {:error, node}}, {ok, failed} -> {ok, [node | failed]}
    end)
    |> then(fn {ok, failed} -> {ok, Enum.reverse(failed)} end)
  end

  defp report_distribution_failure(target_node, error) do
    case IssuesConfig.cloud_config() do
      {:ok, %{client: client, project_id: project_id}} ->
        payload = %{
          "title" => "Cloud IP trie distribution failed to node #{target_node}",
          "description" =>
            "The CloudIPBlocker leader failed to distribute the IP trie to node #{target_node}. " <>
              "Error: #{inspect(error)}",
          "fingerprint" => "cloud-ip-blocker-distribution-#{target_node}",
          "severity" => "warning",
          "source" => "cloud_ip_blocker",
          "project_id" => project_id
        }

        log_incident_result(IncidentReporter.create_incident(client, payload))

      :disabled ->
        Logger.warning(
          "GoodBase.Issues.CloudIPBlocker.Distributor: Cannot report incident, cloud config disabled"
        )
    end
  end

  defp log_incident_result({:ok, _result}), do: :ok

  defp log_incident_result(:dropped) do
    Logger.debug(
      "GoodBase.Issues.CloudIPBlocker.Distributor: Incident report dropped (at capacity)"
    )
  end

  defp log_incident_result({:error, reason}) do
    Logger.warning(
      "GoodBase.Issues.CloudIPBlocker.Distributor: Failed to report incident: #{inspect(reason)}"
    )
  end
end
