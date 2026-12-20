defmodule GoodBase.Plugins.Diagnostics do
  @moduledoc "Read-only observations for one authorized plugin revision. A lease never grants access."
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{DeliveryAdapter, RuleEngine}
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Activation, ActivationCatalog, Reconciler, Store}
  alias GoodBase.Repo

  @doc "Returns the current authorized binding and bounded diagnostics for the same generation."
  def fetch(scope, id) do
    with {:ok, row} <- Activation.get(scope, id) do
      rules = safely(fn -> affected(scope, id) end)
      {workers, reconciliation} = workers(row)

      status = %{
        revision: row.revision,
        generation: row.generation,
        workers: workers,
        reconciliation: reconciliation,
        rules: rules,
        impact: impact(scope, id),
        dependencies: safely(fn -> dependencies(row) end),
        deliveries: safely(fn -> deliveries(row, rules) end)
      }

      case Activation.get(scope, id) do
        {:ok, ^row} -> {:ok, Map.put(row, :diagnostics, status)}
        {:ok, _} -> {:error, :stale}
        error -> error
      end
    end
  end

  defp impact(scope, id) do
    for {name, provider} <- Application.get_env(:goodbase, :plugin_impact_providers, []),
        provider not in [nil, false],
        counts = safely(fn -> provider.impact(scope, id) end),
        is_map(counts) and map_size(counts) > 0,
        into: %{},
        do: {name, counts}
  end

  defp dependencies(row) do
    catalog = Plugins.catalog()
    required = Map.get(catalog.requires, row.plugin_id, [])
    dependents = Map.get(catalog.dependents, row.plugin_id, [])

    active =
      if required ++ dependents == [],
        do: %{},
        else: Map.new(Store.rows(row.account_id), &{&1.plugin_id, &1})

    %{
      blocked_by:
        Enum.reject(required, fn id ->
          active[id] && match?({:ok, _}, ActivationCatalog.lookup(active[id]))
        end),
      needed_by: Enum.filter(dependents, &Map.has_key?(active, &1))
    }
  end

  defp affected(scope, id) do
    case RuleEngine.affected(scope, id) do
      {:ok, rules} -> rules
      {:error, :unauthorized} -> :restricted
    end
  end

  defp workers(%{host_managed: true}), do: {[], :ready}

  defp workers(row) do
    case ActivationCatalog.entries()[row.plugin_id] do
      nil ->
        {:unavailable, :blocked}

      entry ->
        scheduled = for key <- Map.keys(entry.workers), do: {:worker, key}
        live = for key <- entry.live, do: {:live, key}
        observe(row, Enum.sort(scheduled ++ live))
    end
  end

  defp observe(row, keys) do
    ref = Activation.reference(row)

    retained =
      for {kind, key} <- keys, row.generation && key in row.capabilities, do: {ref, kind, key}

    desired = if row.enabled, do: retained, else: []
    {health, local} = local(retained)
    leased = safely(fn -> leases(row, desired) end)

    workers =
      for {kind, key} <- keys do
        id = {ref, kind, key}
        wanted = row.enabled and key in row.capabilities
        observed = observation(id, Map.get(local, id, :unavailable), leased, wanted)
        %{key: key, kind: kind, desired: wanted, observed: observed}
      end

    {workers, reconciliation(row, health, workers)}
  end

  defp local([]), do: {:not_required, %{}}

  defp local(ids) do
    {degraded, local} = Reconciler.observe(ids)
    {if(degraded, do: :degraded, else: :ready), local}
  catch
    :exit, _ -> {:unavailable, %{}}
  end

  defp leases(row, desired) do
    keys = for {_, :worker, key} <- desired, do: key

    if keys == [] do
      MapSet.new()
    else
      result =
        Repo.query!(
          """
          SELECT l.worker_key FROM plugin_worker_leases l JOIN plugin_bindings b ON b.id=l.binding_id
          WHERE b.account_id=$1 AND b.plugin_id=$2 AND b.revision=$3 AND b.generation=$4 AND b.enabled
            AND l.generation=b.generation AND l.worker_key=ANY($5::text[])
            AND l.expires_at>timezone('UTC',clock_timestamp())
          """,
          [
            Ecto.UUID.dump!(row.account_id),
            row.plugin_id,
            row.revision,
            Ecto.UUID.dump!(row.generation),
            keys
          ]
        )

      MapSet.new(result.rows, &hd/1)
    end
  end

  defp observation(_, :started, _, false), do: :stopping
  defp observation(_, _, _, false), do: :not_requested

  defp observation({_, :live, _}, local, _, true) do
    if ActivationCatalog.adapter(:live), do: local, else: :missing_adapter
  end

  defp observation(_, _, :unavailable, true), do: :unavailable

  defp observation({_, :worker, key}, local, leased, true) do
    cond do
      MapSet.member?(leased, key) -> :leased
      local == :started -> :pending
      true -> local
    end
  end

  defp reconciliation(%{status: {:blocked, _}}, _, _), do: :blocked

  defp reconciliation(_, health, workers) do
    states = Enum.map(workers, & &1.observed)

    cond do
      :retrying in states or health == :degraded ->
        :degraded

      :missing_adapter in states or :unavailable in states or health == :unavailable ->
        :unavailable

      :pending in states or :stopping in states ->
        :pending

      true ->
        health
    end
  end

  defp deliveries(%{host_managed: true}, _), do: :unavailable

  defp deliveries(row, rules) do
    case Hooks.runtime().delivery do
      {DeliveryAdapter, _} -> counts(row, rules)
      _ -> :unavailable
    end
  end

  defp counts(row, rules) do
    authorized = if is_list(rules), do: Map.new(rules, &{&1.id, &1.revision}), else: %{}

    result =
      Repo.query!(
        """
        SELECT c.applied,c.duplicates,c.skipped,c.rejected,c.retries,c.failure,c.failed_at
        FROM hook_delivery_counts c JOIN plugin_bindings b ON b.id=c.binding_id
        WHERE b.account_id=$1 AND b.plugin_id=$2 AND b.revision=$3 AND c.revision=b.revision
        UNION ALL
        SELECT c.applied,c.duplicates,c.skipped,c.rejected,c.retries,c.failure,c.failed_at
        FROM hook_delivery_counts c JOIN hook_rules r ON r.id=c.rule_id
        WHERE r.account_id=$1 AND r.enabled AND r.revision=c.revision AND r.bindings->>$2=$4
          AND $5::jsonb->>r.id::text=r.revision::text
          AND r.definition->'then'->>'provider'=$2
        LIMIT 257
        """,
        [
          Ecto.UUID.dump!(row.account_id),
          row.plugin_id,
          row.revision,
          row.generation,
          authorized
        ]
      )

    initial = %{
      applied: 0,
      duplicates: 0,
      skipped: 0,
      rejected: 0,
      retries: 0,
      last_failure: nil,
      includes_rules: is_list(rules)
    }

    Enum.reduce(result.rows, initial, &add/2)
  end

  defp add([a, d, s, r, t, code, time], counts) do
    %{
      counts
      | applied: counts.applied + a,
        duplicates: counts.duplicates + d,
        skipped: counts.skipped + s,
        rejected: counts.rejected + r,
        retries: counts.retries + t,
        last_failure: latest(counts.last_failure, code, time)
    }
  end

  defp latest(previous, code, %NaiveDateTime{} = time)
       when code in ~w(invalid forbidden retired retry) do
    if is_nil(previous) or NaiveDateTime.after?(time, previous.at),
      do: %{code: code, at: time},
      else: previous
  end

  defp latest(previous, _, _), do: previous

  defp safely(fun) do
    fun.()
  catch
    _, _ -> :unavailable
  end
end
