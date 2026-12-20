defmodule GoodBase.Hooks.RuleEngine.Preview do
  @moduledoc false
  alias GoodBase.Hooks
  alias GoodBase.Hooks.RuleEngine.{Compiler, Store}
  alias GoodBase.Plugins.Management
  alias GoodBase.Plugins.Store, as: PluginStore

  @doc "Combines a proposed rule with enabled peers and marks uncertain results after filters."
  def run(r, p, sample, index) do
    h = p.choice.handler
    others = Store.rows(r.account_id, h.key, true) |> Enum.reject(&(&1.id == r.id))

    with {:ok, keys} <- reservations(r.account_id),
         {:ok, _} <- Store.candidate(r, p, true, keys),
         {:ok, _} <- Compiler.evaluate(p, sample) do
      snapshot = Store.snapshot(r.account_id, h.key, index)
      prior = first_code_filter(h)

      plans = [
        {%{r | priority: p.document["priority"]}, {:ok, p, []}}
        | Enum.map(others, &{&1, Store.load(&1, index, snapshot)})
      ]

      {summaries, _} =
        plans
        |> Enum.sort_by(fn {row, _} -> {row.priority, row.id} end)
        |> Enum.map_reduce(false, fn {row, result}, unknown ->
          step(row, result, unknown or row.priority >= prior, sample, h)
        end)

      {:ok, %{rules: summaries, authority: :unchecked, domain_validation: :unchecked}}
    end
  end

  defp first_code_filter(%{kind: :filter, key: key}) do
    Hooks.runtime().catalog.handlers
    |> Map.get(key, [])
    |> Enum.map(& &1.priority)
    |> Enum.min(fn -> 1000 end)
  end

  defp first_code_filter(_), do: 1000

  defp reservations(account) do
    Management.override_keys(PluginStore.rows(account))
  end

  defp step(row, {:error, reason}, unknown, _, h) do
    blocked = reason not in [:inactive, :stale_binding]
    status = if blocked, do: :unavailable, else: reason

    {%{id: row.id, revision: row.revision, eligibility: status, matched: :indeterminate},
     unknown or (blocked and h.kind == :filter)}
  end

  defp step(row, {:ok, plan, _}, unknown, sample, h) do
    base = %{id: row.id, revision: row.revision, eligibility: :ready}

    case {unknown, Compiler.evaluate(plan, sample)} do
      {false, {:ok, result}} ->
        {Map.merge(base, summary(plan, result)), result.matched and h.kind == :filter}

      _ ->
        {Map.put(base, :matched, :indeterminate), true}
    end
  end

  defp summary(p, result) do
    c = p.choice

    keys =
      for {k, _} <- result.inputs,
          c.inputs[k][:preview] == true,
          visible?(p.document["then"]["inputs"][k], c),
          do: k

    plan =
      if result.matched,
        do: %{
          key: c.handler.id,
          mode: c.handler.mode,
          inputs: Map.take(result.inputs, keys),
          redacted: Map.keys(result.inputs) -- keys
        }

    %{matched: result.matched, nodes: result.nodes, plan: plan}
  end

  defp visible?(%{"field" => id}, c), do: c.fields[id][:preview] == true
  defp visible?(_, _), do: true
end
