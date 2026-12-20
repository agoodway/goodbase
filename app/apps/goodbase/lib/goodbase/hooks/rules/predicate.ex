defmodule GoodBase.Hooks.RuleEngine.Predicate do
  @moduledoc false
  alias GoodBase.Hooks.RuleEngine.{Compiler, Mapper}

  @doc "Checks predicate depth, node count, allowed fields and typed operands."
  def validate(tree, fields) do
    count(tree, fields, 1, 0, "/when")
    :ok
  catch
    {:bad, path} -> Compiler.invalid(path)
  end

  defp count(_, _, depth, n, path) when depth > 5 or n >= 32, do: throw({:bad, path})
  defp count(%{"always" => true} = m, _, _, n, _) when map_size(m) == 1, do: n + 1

  defp count(%{"not" => child} = m, f, d, n, p) when map_size(m) == 1,
    do: count(child, f, d + 1, n + 1, p <> "/not")

  for key <- ~w(all any) do
    defp count(%{unquote(key) => [_ | _] = xs} = m, f, d, n, p) when map_size(m) == 1 do
      Enum.with_index(xs)
      |> Enum.reduce(n + 1, fn {x, i}, a -> count(x, f, d + 1, a, "#{p}/#{unquote(key)}/#{i}") end)
    end
  end

  defp count(%{"field" => id, "op" => op} = m, f, _, n, p) do
    spec = f[id]
    if !match?(%{predicate: true}, spec) or not leaf?(op, m, spec), do: throw({:bad, p})
    n + 1
  end

  defp count(_, _, _, _, p), do: throw({:bad, p})
  defp leaf?(op, m, _) when op in ~w(exists is_null), do: map_size(m) == 2

  defp leaf?("in", %{"value" => xs} = m, s) when is_list(xs),
    do:
      map_size(m) == 3 and length(xs) in 1..20 and
        Enum.all?(xs, &(not is_nil(&1) and Mapper.scalar?(&1, s)))

  defp leaf?(op, %{"value" => v} = m, s),
    do:
      map_size(m) == 3 and not is_nil(v) and Mapper.scalar?(v, s) and
        (op in ~w(eq neq) or (s.type == :integer and op in ~w(lt lte gt gte)))

  defp leaf?(_, _, _), do: false

  @doc "Evaluates a validated predicate and records the result at each visited document path."
  def evaluate(tree, sample), do: visit(tree, sample, "/when")

  defp visit(tree, sample, path) do
    {value, nodes} = run(tree, sample, path)
    {value, nodes ++ [%{path: path, result: value}]}
  end

  defp run(%{"always" => true}, _, _), do: {true, []}

  defp run(%{"not" => x}, s, p) do
    {v, n} = visit(x, s, p <> "/not")
    {if(v == :unknown, do: v, else: not v), n}
  end

  defp run(%{"field" => id, "op" => op} = m, s, _),
    do: {compare(op, Map.fetch(s, id), m["value"]), []}

  defp run(m, s, p) do
    [{k, xs}] = Map.to_list(m)

    {vs, nodes} =
      Enum.with_index(xs, fn x, i -> visit(x, s, "#{p}/#{k}/#{i}") end) |> Enum.unzip()

    dominant = k == "any"

    value =
      cond do
        dominant in vs -> dominant
        :unknown in vs -> :unknown
        true -> not dominant
      end

    {value, List.flatten(nodes)}
  end

  defp compare("exists", v, _), do: v != :error
  defp compare("is_null", v, _), do: v == {:ok, nil}
  defp compare(_, v, _) when v in [:error, {:ok, nil}], do: :unknown

  defp compare(op, {:ok, x}, v) do
    case op do
      "eq" -> x === v
      "neq" -> x !== v
      "in" -> x in v
      "lt" -> x < v
      "lte" -> x <= v
      "gt" -> x > v
      "gte" -> x >= v
    end
  end
end
