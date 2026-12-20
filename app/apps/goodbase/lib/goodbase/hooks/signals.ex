defmodule GoodBase.Hooks.Signals do
  @moduledoc "Canonical live projection and closed, versioned PgFlow wire format."
  alias GoodBase.Hooks.{Binding, Event, Rule, Schema, Selection, Target}
  alias Jido.Signal

  @doc "Builds the CloudEvents projection of an admitted event."
  def signal(e, d) do
    Signal.new!(e.key, e.data,
      id: e.id,
      source: d.source,
      time: DateTime.to_iso8601(e.occurred_at),
      subject: "/accounts/" <> e.account_id
    )
  end

  @doc "Encodes one durable target."
  def input(e, d, t) do
    %{
      "v" => 1,
      "event" => %{
        "id" => e.id,
        "key" => e.key,
        "version" => e.version,
        "time" => DateTime.to_iso8601(e.occurred_at),
        "source" => d.source,
        "data" => e.data
      },
      "context" => %{"account_id" => e.account_id, "correlation_id" => e.correlation_id},
      "target" =>
        Map.merge(%{"handler_id" => t.handler_id, "contract_version" => d.version}, address(t))
    }
  end

  defp address(%{owner: :host}), do: %{}
  defp address(%{binding: %Binding{} = b}), do: encode_binding(b)

  defp address(%{rule: %Rule{} = r}) do
    %{
      "rule" => %{
        "id" => r.id,
        "revision" => r.revision,
        "priority" => r.priority,
        "action_id" => r.action_id,
        "provider" => provider(r.provider),
        "version" => r.version,
        "bindings" => Enum.map(r.bindings, &encode_binding/1),
        "inputs" => r.inputs,
        "lineage" => r.lineage,
        "grant" => r.grant,
        "capabilities" => Enum.map(r.capabilities, fn {k, {:plugin, p}, h} -> [k, p, h] end)
      }
    }
  end

  defp provider(:host), do: nil
  defp provider(p), do: p
  defp encode_binding(b), do: %{"plugin_id" => b.plugin_id, "generation" => b.generation}

  @doc "Checks the encoded size before insertion or execution."
  def bounded?(input), do: byte_size(Jason.encode!(input)) <= 65_536

  @doc "Validates by reconstructing the canonical envelope and exact target."
  def decode(rt, input) do
    with %{"v" => 1, "event" => raw, "context" => ctx, "target" => address} <- input,
         true <- bounded?(input),
         %{kind: :emit} = d <- rt.catalog.definitions[raw["key"]],
         {:ok, e} <- event(raw, ctx, d),
         t <- target(address, e.account_id),
         true <- input(e, d, t) === input do
      case Selection.restore(rt, d, e.account_id, t) do
        {_, ^t} -> {:ok, e, t}
        nil -> classify_unresolved_target(rt, e, t)
      end
    else
      _ -> :invalid
    end
  rescue
    _ -> :invalid
  end

  defp classify_unresolved_target(
         rt,
         e,
         %Target{owner: {:plugin, p}, binding: b, handler_id: id} = t
       ) do
    installed = Map.get(rt.catalog.handlers, e.key, [])

    if Schema.id?(p) and Schema.id?(id) and Schema.uuid?(b.generation) and
         not Enum.any?(installed, &(&1.owner == t.owner and &1.id == id)) do
      {:plugin_unavailable, e, t}
    else
      :invalid
    end
  end

  defp classify_unresolved_target(_, _, _), do: :invalid

  defp event(raw, ctx, d) do
    with true <- Schema.uuid?(ctx["account_id"]) and Schema.uuid?(raw["id"]),
         true <- is_nil(ctx["correlation_id"]) or is_binary(ctx["correlation_id"]),
         true <- Schema.valid?(raw["data"], d.input),
         {:ok, time, 0} <- DateTime.from_iso8601(raw["time"]) do
      {:ok,
       %Event{
         id: raw["id"],
         key: d.key,
         version: d.version,
         account_id: ctx["account_id"],
         correlation_id: ctx["correlation_id"],
         occurred_at: time,
         data: raw["data"]
       }}
    end
  end

  defp target(%{"rule" => r} = a, id) do
    rule = %Rule{
      id: r["id"],
      account_id: id,
      revision: r["revision"],
      priority: r["priority"],
      action_id: r["action_id"],
      provider: r["provider"] || :host,
      version: r["version"],
      bindings: Enum.map(r["bindings"], &restore_binding(&1, id)),
      inputs: r["inputs"],
      lineage: r["lineage"],
      grant: r["grant"],
      capabilities: Enum.map(r["capabilities"], fn [k, p, h] -> {k, {:plugin, p}, h} end)
    }

    %Target{owner: {:rule, rule.id}, mode: :durable, handler_id: a["handler_id"], rule: rule}
  end

  defp target(%{"plugin_id" => p} = a, id),
    do: %Target{
      owner: {:plugin, p},
      handler_id: a["handler_id"],
      mode: :durable,
      binding: restore_binding(a, id)
    }

  defp target(a, _), do: %Target{owner: :host, handler_id: a["handler_id"], mode: :durable}

  defp restore_binding(a, id),
    do: %Binding{account_id: id, plugin_id: a["plugin_id"], generation: a["generation"]}

  @doc "Hashes the occurrence and pinned effect identity, independent of retry count."
  def effect_key(e, t) do
    b = t.binding
    base = [1, e.account_id, e.id, b && b.plugin_id, b && b.generation, t.handler_id]

    fields =
      case t.rule do
        nil ->
          base

        r ->
          vector =
            Enum.map(r.bindings, &[&1.account_id, &1.plugin_id, &1.generation]) |> Enum.sort()

          base ++ [r.id, r.revision, provider(r.provider), r.action_id, r.version, vector]
      end

    :crypto.hash(:sha256, Jason.encode!(fields)) |> Base.url_encode64(padding: false)
  end
end
