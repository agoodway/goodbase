defmodule GoodBase.Runtime.Production.IncidentService.Links do
  @moduledoc """
  Optional trusted LINK coordinator, never the Issues adapter itself. wake/1
  only signals a separately bounded durable scanner. statuses/2 verifies the
  scoped local row and its current occurrence. No evidence crosses this API.
  """
  alias GoodBase.Runtime.IncidentSink
  @doc "Return the active local delivery modes for this tenant."
  @callback capabilities(IncidentSink.tenant()) :: [:existing | :local_performance] | :unavailable
  @doc "Notify a supervised bounded scanner that delivery work may be due."
  @callback wake(binary()) :: :ok
  @doc "Revalidate this exact occurrence in the tenant before local lookup."
  @callback reverse_lookup(IncidentSink.tenant(), binary()) :: :ok | :not_found | :unsupported
  @doc "Verify both the local link and its target occurrence at read time."
  @callback status(IncidentSink.tenant(), binary()) :: IncidentSink.link()

  @doc "Resolve one tenant page under a single live capability check."
  @callback statuses(IncidentSink.tenant(), [binary()]) :: {list(), map()} | :unavailable
  @optional_callbacks statuses: 2

  @doc "Resolve only operator-selected local capabilities, failing closed on absence."
  @spec capabilities(module() | nil, IncidentSink.tenant()) ::
          [:existing | :local_performance] | :unavailable
  def capabilities(nil, _), do: :unavailable
  def capabilities(module, tenant), do: safe(fn -> module.capabilities(tenant) end)

  @doc "Signal a due scan without coupling attachment success to sealing."
  @spec wake(module() | nil, binary()) :: :ok | :unavailable
  def wake(nil, _), do: :ok
  def wake(module, deployment), do: safe(fn -> module.wake(deployment) end)

  @doc "Require fresh occurrence verification before the local reverse query."
  @spec reverse(module() | nil, IncidentSink.tenant(), binary()) ::
          :ok | :not_found | :unsupported
  def reverse(nil, _, _), do: :unsupported

  def reverse(module, tenant, id) do
    IncidentSink.reverse_status(
      capabilities(module, tenant),
      safe(fn -> module.reverse_lookup(tenant, id) end)
    )
  end

  @doc "Suppress historical identifiers if the binding is no longer available."
  @spec statuses(module() | nil, [map()]) :: map()
  def statuses(module, rows) do
    {off, active} = Enum.split_with(rows, &(&1.link == :off))
    initial = Map.new(off, &{&1.id, :off})

    active
    |> Enum.group_by(&Map.take(&1, [:deployment, :account_id]))
    |> Enum.reduce(initial, fn {tenant, group}, acc ->
      ids = Enum.map(group, & &1.id)

      {modes, links} = lookup_page(module, tenant, ids)

      Enum.reduce(group, acc, fn row, map ->
        Map.put(map, row.id, IncidentSink.project(row.link, modes, links[row.id]))
      end)
    end)
  end

  defp lookup_page(module, tenant, ids) do
    case safe(fn -> lookup(module, tenant, ids) end) do
      {modes, results} when is_map(results) -> {modes, results}
      _ -> {:unavailable, %{}}
    end
  end

  defp lookup(module, tenant, ids) do
    if function_exported?(module, :statuses, 2) do
      module.statuses(tenant, ids)
    else
      case capabilities(module, tenant) do
        :unavailable -> :unavailable
        modes -> {modes, Map.new(ids, &{&1, module.status(tenant, &1)})}
      end
    end
  end

  defp safe(fun) do
    fun.()
  catch
    _, _ -> :unavailable
  end
end
