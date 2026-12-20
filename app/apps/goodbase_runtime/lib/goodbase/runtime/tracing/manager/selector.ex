defmodule GoodBase.Runtime.Tracing.Manager.Selector do
  @moduledoc false
  alias GoodBase.Runtime.SourceIndex
  alias GoodBase.Runtime.Tracing.Manager.Request

  @doc "Expands validated selectors to at most 16 eligible exports across four modules, rejecting broader requests."
  @spec resolve(SourceIndex.t(), map()) :: {:ok, map()} | {:error, atom()}
  def resolve(index, %{"modules" => modules, "mfas" => mfas}) do
    names = Enum.uniq(modules ++ Enum.map(mfas, &Request.module_name/1))

    if length(names) > 4 do
      {:error, :scope_too_broad}
    else
      entries = Enum.map(names, &expand(index, &1, &1 in modules))
      select(entries, mfas)
    end
  catch
    :throw, reason -> {:error, reason}
    :error, :badarg -> {:error, :code_changed}
  end

  defp expand(index, name, all?) do
    case SourceIndex.lookup(index, name) do
      {:ok, entry} ->
        nifs = :erlang.get_module_info(entry.module, :nifs)
        groups = Enum.group_by(entry.exports, &classify(&1, entry, nifs))
        eligible = Map.get(groups, :eligible, [])
        if eligible == [], do: throw(:invalid_selector)
        excluded = Map.new(Map.delete(groups, :eligible), fn {k, v} -> {k, length(v)} end)
        exports = Map.new(eligible, fn {f, a} -> {"#{name}.#{f}/#{a}", {entry, f, a}} end)
        %{all?: all?, exports: exports, excluded: excluded}

      {:error, reason} when reason in [:code_changed, :artifact_mismatch] ->
        throw(:code_changed)

      _ ->
        throw(:invalid_selector)
    end
  end

  defp classify({f, a} = key, entry, nifs) do
    name = Atom.to_string(f)

    cond do
      key in nifs or :erlang.is_builtin(entry.module, f, a) -> "native"
      String.starts_with?(name, "MACRO-") -> "macro"
      f in [:module_info, :behaviour_info] or String.starts_with?(name, "__") -> "compiler"
      not Regex.match?(~r/\A[a-z_][a-zA-Z0-9_]*[?!]?\z/, name) -> "unsupported"
      generated?(entry.source, key) -> "generated"
      true -> :eligible
    end
  end

  defp generated?({:ok, source}, key), do: not Map.has_key?(source.definitions, key)
  defp generated?(_, _), do: false

  defp select(entries, mfas) do
    exports = Enum.reduce(entries, %{}, &Map.merge(&2, &1.exports))
    whole = Enum.filter(entries, & &1.all?)
    labels = Enum.uniq(mfas ++ Enum.flat_map(whole, &Map.keys(&1.exports))) |> Enum.sort()

    cond do
      not Enum.all?(mfas, &Map.has_key?(exports, &1)) ->
        {:error, :invalid_selector}

      length(labels) > 16 or Enum.any?(labels, &(byte_size(&1) > 256)) ->
        {:error, :scope_too_broad}

      true ->
        defs =
          Enum.with_index(labels, 1)
          |> Enum.map(fn {label, i} -> definition(label, exports[label], i) end)

        {:ok, %{definitions: defs, excluded: Enum.reduce(whole, %{}, &merge_counts/2)}}
    end
  end

  defp merge_counts(entry, counts), do: Map.merge(counts, entry.excluded, fn _, a, b -> a + b end)

  defp definition(label, {entry, f, a}, i) do
    "code_" <> hex = entry.code_id
    {hint, source} = location(SourceIndex.definition(entry, f, a))
    public = %{"id" => "d#{i}", "mfa" => label, "code_id" => entry.code_id, "source" => source}

    %{
      mfa: {entry.module, f, a},
      md5: Base.decode16!(hex, case: :lower),
      hint: hint,
      public: public
    }
  end

  defp location({:ok, h}) do
    {h,
     %{
       "kind" => Atom.to_string(h.kind),
       "workspace" => Atom.to_string(h.workspace),
       "line" => h.line,
       "path" => h.path
     }}
  end

  defp location(_), do: {nil, nil}

  @doc "Returns public definitions with source locations cleared when the original hints can no longer be verified."
  @spec refresh(SourceIndex.t(), list()) :: list()
  def refresh(index, defs) do
    names = for %{hint: h, public: d} <- defs, h != nil, do: Request.module_name(d["mfa"])
    entries = Map.new(Enum.uniq(names), &{&1, SourceIndex.lookup(index, &1)})
    Enum.map(defs, &refresh_one(&1, entries))
  end

  defp refresh_one(%{hint: hint, public: d, mfa: {_, f, a}}, entries) do
    with {:ok, entry} <- entries[Request.module_name(d["mfa"])],
         {:ok, ^hint} <- SourceIndex.definition(entry, f, a) do
      d
    else
      _ -> Map.put(d, "source", nil)
    end
  end
end
