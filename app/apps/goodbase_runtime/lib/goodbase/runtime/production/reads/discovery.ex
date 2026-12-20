defmodule GoodBase.Runtime.Production.Reads.Discovery do
  @moduledoc "Account-specific capabilities for the reachable production directory."
  alias GoodBase.Runtime.Production.{Directory, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.Reads.Envelope

  @doc "Report only the verified reader's effective capabilities and configured rules."
  @spec read(Directory.t(), TenantGrant.grant(), map(), map()) :: Directory.result()
  def read(directory, grant, %{params: args} = request, state) when is_map(args) do
    limit = Map.get(args, "limit", 10)

    with true <- Map.keys(args) in [[], ["limit"]] and limit in 1..25,
         {:ok, page} <- Directory.discover(directory, grant, limit),
         {:ok, account} <-
           Policy.account(directory.policy, grant.policy, grant.binding.account_id),
         {:ok, allowed} <- incidents?(directory, grant, state) do
      data = data(directory, page, account, state, allowed)
      codes = if page.truncated, do: [:truncation], else: []
      codes = if page.partial, do: [:incomplete | codes], else: codes

      result = %{
        data: data,
        as_of: DateTime.to_iso8601(request.now),
        next_cursor: nil,
        coverage: Envelope.coverage("production_directory", codes),
        omitted: []
      }

      {:ok, Envelope.build(grant, request, result)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_request}
    end
  end

  def read(_, _, _, _), do: {:error, :invalid_request}

  defp data(directory, page, account, state, allowed) do
    caps = if page.nodes == [], do: ["nodes"], else: ~w(nodes observations observation)
    limits = Policy.limits(directory.policy)

    %{
      "nodes" => page.nodes,
      "partial" => page.partial,
      "truncated" => page.truncated,
      "capabilities" => if(allowed, do: caps ++ ~w(incidents incident), else: caps),
      "limits" => %{
        "history_seconds" => limits.history_seconds,
        "history_events" => min(limits.account_events, limits.node_events),
        "read_ms" => limits.read_ms,
        "response_bytes" => limits.response_bytes,
        "incident_events" => limits.incident_events,
        "retention_seconds" => limits.retention_seconds
      },
      "rules" =>
        Enum.map(account.rules, &rule(&1, state.rule_enabled?.(account.id, &1.id) === true)),
      "sink" => sink(account, state)
    }
  end

  defp sink(account, state) do
    cond do
      Enum.all?(account.rules, &(&1.link == :off)) -> "off"
      state.sink_available?.(account.id) -> "available"
      true -> "unavailable"
    end
  end

  defp incidents?(_, _, %{incidents: read}) when not is_function(read, 2), do: {:ok, false}

  defp incidents?(directory, grant, _) do
    request = %{grant.binding | operation: :incidents}

    with {:ok, principal} <- directory.principal.(request),
         {:ok, _} <-
           TenantGrant.read(
             directory.policy,
             directory.active.(),
             request,
             principal,
             directory.clock.()
           ) do
      {:ok, true}
    else
      {:error, :store_unavailable} = error -> error
      _ -> {:ok, false}
    end
  end

  defp rule(rule, enabled) do
    %{
      "id" => rule.id,
      "action" => Map.get(rule, :action, "all"),
      "kind" => Atom.to_string(rule.kind),
      "enabled" => enabled,
      "reason" => if(not enabled, do: "unavailable"),
      "threshold_us" => if(rule.kind == :slow_liveview, do: rule.threshold_ms * 1000)
    }
  end
end
