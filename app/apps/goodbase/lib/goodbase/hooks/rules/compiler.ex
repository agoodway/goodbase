defmodule GoodBase.Hooks.RuleEngine.Compiler do
  @moduledoc "Closed JSON rule language. Use decode/1 at the raw JSON boundary."
  alias GoodBase.Hooks.RuleEngine.{Mapper, Predicate}

  @doc "Decodes bounded raw JSON while rejecting duplicate object keys at every depth."
  def decode(json) when is_binary(json) and byte_size(json) <= 16_384 do
    value = unique(Jason.decode!(json, objects: :ordered_objects), 0)
    bounded!(value)
    {:ok, value}
  rescue
    _ -> invalid()
  catch
    :invalid -> invalid()
  end

  def decode(_), do: invalid()

  defp unique(%Jason.OrderedObject{values: entries}, depth) when depth <= 12 do
    map = Map.new(entries, fn {k, v} -> {k, unique(v, depth + 1)} end)
    if map_size(map) != length(entries), do: throw(:invalid)
    map
  end

  defp unique(xs, d) when is_list(xs) and d <= 12, do: Enum.map(xs, &unique(&1, d + 1))
  defp unique(v, d) when d <= 12, do: v
  defp unique(_, _), do: throw(:invalid)

  @doc "Throws `:invalid` for unsupported values or excessive depth, string size or encoded size."
  def bounded!(value) do
    budget(value, 0, 16_384)
    if byte_size(Jason.encode!(value)) > 16_384, do: throw(:invalid)
  end

  defp budget(_, d, b) when d > 12 or b < 0, do: throw(:invalid)

  defp budget(m, d, b) when is_non_struct_map(m),
    do:
      Enum.reduce(m, b - 1, fn
        {k, v}, acc when is_binary(k) -> budget(v, d + 1, budget(k, d, acc))
        _, _ -> throw(:invalid)
      end)

  defp budget(xs, d, b) when is_list(xs), do: Enum.reduce(xs, b - 1, &budget(&1, d + 1, &2))

  defp budget(x, _, b) when is_binary(x) and byte_size(x) <= 1024 do
    if not String.valid?(x) or String.contains?(x, <<0>>), do: throw(:invalid)
    b - byte_size(x) - 1
  end

  defp budget(x, _, b)
       when is_boolean(x) or is_nil(x) or
              x in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
       do: b - 1

  defp budget(_, _, _), do: throw(:invalid)

  @doc "Builds a validation error containing only the document path and error code."
  def invalid(path \\ "", code \\ :invalid), do: {:error, {:invalid, [%{path: path, code: code}]}}

  @doc "Checks a decoded document against approved choices and returns its execution plan."
  def compile(doc, index) do
    bounded!(doc)

    with %{
           "format" => 1,
           "hook" => key,
           "hook_version" => hv,
           "priority" => p,
           "when" => predicate,
           "then" => choice
         }
         when map_size(doc) == 6 and p in 0..999 <- doc,
         %{
           "kind" => kind,
           "key" => id,
           "provider" => provider,
           "version" => v,
           "inputs" => inputs
         }
         when map_size(choice) == 5 <- choice,
         %{handler: h} = c <- index[{key, id}],
         true <-
           h.version === hv and h.action_version === v and
             to_string(h.action_provider) == provider and kind == result(h.kind),
         true <- kind != "override" or predicate == %{"always" => true},
         :ok <- Predicate.validate(predicate, c.fields),
         :ok <- Mapper.validate(inputs, c) do
      {:ok, %{choice: c, document: doc}}
    else
      {:error, _} = e -> e
      _ -> invalid()
    end
  rescue
    _ -> invalid()
  catch
    :invalid -> invalid()
  end

  @doc "Returns the rule language operation corresponding to a hook kind."
  def result(:check), do: "deny"
  def result(:resolve), do: "override"
  def result(:emit), do: "action"
  def result(k), do: Atom.to_string(k)

  @doc "Evaluates a validated plan against projected fields without running its callback."
  def evaluate(%{choice: c, document: doc}, sample) do
    bounded!(sample)

    if Mapper.valid?(sample, c.fields) do
      {truth, nodes} = Predicate.evaluate(doc["when"], sample)

      inputs =
        if truth == true, do: Mapper.map(doc["then"]["inputs"], sample, c.inputs), else: %{}

      if truth != true or Mapper.valid?(inputs, c.inputs),
        do: {:ok, %{matched: truth == true, nodes: nodes, inputs: inputs}},
        else: invalid("/then/inputs")
    else
      invalid("/sample")
    end
  rescue
    _ -> invalid("/sample")
  catch
    :invalid -> invalid("/sample")
  end
end
