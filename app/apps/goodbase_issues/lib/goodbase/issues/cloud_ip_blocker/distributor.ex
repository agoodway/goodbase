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

  Timed-out distribution tasks are killed (`on_timeout: :kill_task`) and
  recorded as failed nodes rather than crashing the caller.

  Returns `{succeeded_count, failed_nodes}`.
  """
  @spec broadcast(Iptrie.t(), keyword()) :: {non_neg_integer(), [node()]}
  def broadcast(trie, opts \\ []) do
    nodes = Keyword.get_lazy(opts, :nodes, &Node.list/0)
    timeout = Keyword.get(opts, :timeout, @erpc_timeout + 5_000)
    push_fun = Keyword.get(opts, :push_fun, &push_to_node/2)

    case nodes do
      [] ->
        {0, []}

      nodes ->
        nodes
        |> Task.async_stream(&push_fun.(&1, trie),
          timeout: timeout,
          ordered: true,
          on_timeout: :kill_task
        )
        |> Enum.zip(nodes)
        |> summarize_results()
    end
  end

  @doc """
  Pushes `trie` to a single cluster node via `:erpc.call/5`, reporting a
  GoodIssues Cloud incident if distribution fails.
  """
  @spec push_to_node(node(), Iptrie.t()) :: {:ok, node()} | {:error, node()}
  def push_to_node(target_node, trie) do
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

  defp summarize_results(results) do
    Enum.reduce(results, {0, []}, fn
      {{:ok, {:ok, _node}}, _target}, {ok, failed} ->
        {ok + 1, failed}

      {{:ok, {:error, target_node}}, _target}, {ok, failed} ->
        {ok, [target_node | failed]}

      {{:exit, reason}, target_node}, {ok, failed} ->
        Logger.warning(
          "GoodBase.Issues.CloudIPBlocker.Distributor: Distribution task exited for #{target_node}: " <>
            "#{inspect(reason)}"
        )

        report_distribution_failure(target_node, {:exit, reason})
        {ok, [target_node | failed]}
    end)
    |> then(fn {ok, failed} -> {ok, Enum.reverse(failed)} end)
  end

  defp report_distribution_failure(target_node, error) do
    case IssuesConfig.cloud_config() do
      {:ok, %{client: client, project_id: project_id}} ->
        payload = %{
          title: "Cloud IP trie distribution failed to node #{target_node}",
          fingerprint: "cloud-ip-blocker-distribution-#{target_node}",
          severity: "warning",
          source: "cloud_ip_blocker",
          project_id: project_id,
          context: %{
            target_node: to_string(target_node),
            leader_node: to_string(node()),
            error: inspect(error, limit: 10, printable_limit: 256)
          }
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
