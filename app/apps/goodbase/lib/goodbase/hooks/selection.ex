defmodule GoodBase.Hooks.Selection do
  @moduledoc "Builds an ordered plan from installed callbacks and immutable selections."
  alias GoodBase.Hooks.{Binding, Catalog, Error, Rule, Schema, Target}

  @doc "Selects installed work. Effective discovery omits rules and routing."
  def plan(rt, ctx, d, data) do
    installed = Map.get(rt.catalog.handlers, d.key, [])

    with {:ok, candidates} <- route(rt.delivery, d, installed, data),
         {host, plugins} <- Enum.split_with(candidates, &(&1.owner == :host)),
         {:ok, enabled} <- activated(rt.activation, ctx.account_id, plugins),
         {:ok, rules} <- rules(rt, ctx, d, data) do
      work = Enum.map(host, &entry(&1, nil, nil)) ++ enabled ++ rules

      ordered(work)
    end
  end

  defp ordered(work) do
    if Enum.uniq_by(work, fn {h, _} -> Catalog.identity(h) end) == work do
      {:ok, Enum.sort_by(work, fn {h, _} -> Catalog.order(h) end)}
    else
      :invalid
    end
  end

  defp route({m, s}, %{kind: :emit} = d, list, data) when data != :effective do
    if function_exported?(m, :candidates, 2) do
      ids = m.candidates(d, s)
      index = Map.new(list, &{Catalog.identity(&1), &1})

      if Schema.proper_list?(ids) and ids -- Map.keys(index) == [],
        do: {:ok, Enum.map(ids, &Map.fetch!(index, &1))},
        else: :invalid
    else
      {:ok, list}
    end
  end

  defp route(_, _, list, _), do: {:ok, list}

  defp activated(_, _, []), do: {:ok, []}

  defp activated({m, s}, account, list) do
    index = Map.new(list, &{Catalog.identity(&1), &1})
    summaries = Enum.map(list, &Map.put(Catalog.summary(&1), :key, &1.key))

    collect(m.select(account, summaries, s), fn
      {identity, b} when is_map_key(index, identity) ->
        h = index[identity]
        if bound?(b, account, h.owner), do: entry(h, b, nil)

      _ ->
        nil
    end)
  end

  defp rules(%{rules: nil}, _, _, _), do: {:ok, []}

  defp rules(_, _, _, :effective), do: {:ok, []}

  defp rules(%{rules: {m, s}} = rt, ctx, d, data) do
    if :rule in d.consumers do
      collect(m.select(ctx, d, data, s), &rule(rt, d, ctx.account_id, &1))
    else
      {:ok, []}
    end
  end

  defp collect({:ok, rows}, fun) do
    if Schema.proper_list?(rows) do
      entries = Enum.map(rows, fun)
      if nil in entries, do: :invalid, else: {:ok, entries}
    else
      :invalid
    end
  end

  defp collect({:error, _} = error, _), do: error

  defp collect(_, _), do: :invalid

  defp rule(rt, d, account, %Rule{} = r) do
    with true <- Schema.exact?(r, %Rule{}),
         %{} = h <- rt.catalog.actions[{d.key, r.action_id}],
         true <-
           r.account_id == account and Schema.uuid?(r.id) and Schema.positive?(r.revision) and
             is_integer(r.priority),
         true <- h.action_provider === r.provider and h.action_version === r.version,
         true <- h.capabilities === r.capabilities and valid_vector?(r, account),
         true <-
           is_non_struct_map(r.inputs) and Schema.proper_list?(r.lineage) and
             plain?([r.inputs, r.lineage, r.grant]) do
      entry(%{h | owner: {:rule, r.id}, priority: r.priority}, nil, r)
    else
      _ -> nil
    end
  end

  defp rule(_, _, _, _), do: nil

  defp plain?(x) when is_non_struct_map(x),
    do: Enum.all?(x, fn {k, v} -> is_binary(k) and String.valid?(k) and plain?(v) end)

  defp plain?(x) when is_list(x), do: not List.improper?(x) and Enum.all?(x, &plain?/1)

  defp plain?(x) when is_binary(x), do: String.valid?(x)

  defp plain?(x), do: is_integer(x) or is_boolean(x) or is_nil(x)

  defp valid_vector?(r, account) do
    Schema.proper_list?(r.bindings) and length(r.bindings) == length(r.capabilities) and
      Enum.zip(r.bindings, r.capabilities)
      |> Enum.all?(fn {b, {_, owner, _}} -> bound?(b, account, owner) end)
  end

  defp bound?(%Binding{account_id: a, plugin_id: p, generation: g} = b, a, {:plugin, p}),
    do: Schema.exact?(b, %Binding{}) and Schema.uuid?(g)

  defp bound?(_, _, _), do: false

  defp entry(h, b, r),
    do: {h, %Target{owner: h.owner, handler_id: h.id, mode: h.mode, binding: b, rule: r}}

  @doc "Reconstructs a target exclusively from the current catalog."
  def restore(rt, d, account, %Target{rule: %Rule{} = r} = target) do
    case rule(rt, d, account, r) do
      {_, ^target} = pair -> pair
      _ -> nil
    end
  end

  def restore(rt, d, account, %Target{rule: nil, binding: b} = target) do
    Enum.find_value(Map.get(rt.catalog.handlers, d.key, []), fn h ->
      pair = entry(h, b, nil)

      if elem(pair, 1) === target and
           ((h.owner == :host and is_nil(b)) or bound?(b, account, h.owner)),
         do: pair
    end)
  end

  def restore(_, _, _, _), do: nil

  @doc "Checks every captured generation and rule revision without reselection."
  def current?(rt, {h, t}) do
    case check(rt, h, t) do
      true ->
        :ok

      false ->
        {:error, %Error{key: h.key, handler_id: h.id, code: :stale_binding}}

      failure ->
        {:error, %Error{key: h.key, handler_id: h.id, code: :selection_failed, reason: failure}}
    end
  end

  defp check(%{rules: {m, s}} = rt, _, %{rule: %Rule{} = r}) do
    with true <- m.current?(r, s) do
      Enum.zip(r.bindings, r.capabilities)
      |> Enum.reduce_while(true, fn {b, id}, _ ->
        continue(active?(rt, b, id))
      end)
    end
  end

  defp check(_, _, %{binding: nil}), do: true

  defp check(rt, h, t), do: active?(rt, t.binding, Catalog.identity(h))

  defp continue(true), do: {:cont, true}

  defp continue(failure), do: {:halt, failure}

  defp active?(%{activation: {m, s}}, b, id), do: m.current?(b, id, s)
end
