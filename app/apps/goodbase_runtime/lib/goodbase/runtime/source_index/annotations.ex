defmodule GoodBase.Runtime.SourceIndex.Annotations do
  @moduledoc "Reduces Elixir debug metadata and matching BEAM function annotations to locations."

  @doc "Extracts only user definitions with an unambiguous file origin."
  @spec extract(binary(), module(), binary(), binary()) ::
          {:ok, map()} | {:error, :debug_unavailable}
  def extract(beam, module, absolute, relative) do
    with {:ok, {^module, [debug_info: {:debug_info_v1, :elixir_erl, {:elixir_v1, debug, _}}]}} <-
           :beam_lib.chunks(beam, [:debug_info]),
         %{module: ^module, file: ^absolute, definitions: definitions} <- debug,
         true <- debug.relative_file in [relative, absolute],
         {:ok, {^module, [abstract_code: {:raw_abstract_v1, forms}]}} <-
           :beam_lib.chunks(beam, [:abstract_code]) do
      files = Enum.map([relative, absolute], &String.to_charlist/1)
      functions = functions(forms, files)
      initial = %{definitions: %{}, calls: MapSet.new(), callbacks: %{}}
      annotations = Enum.reduce(definitions, initial, &add(&1, functions, &2))
      {:ok, Map.put(annotations, :closures, closures(beam, annotations.definitions))}
    else
      _ -> {:error, :debug_unavailable}
    end
  end

  # Ecto commonly runs inside a transaction closure. Match only real BEAM
  # locals to an enclosing user definition; its call line must still verify.
  defp closures(beam, definitions) do
    parents = Map.new(definitions, fn {{fun, arity} = key, _} -> {"-#{fun}/#{arity}", key} end)

    case :beam_lib.chunks(beam, [:locals]) do
      {:ok, {_, [locals: locals]}} ->
        for {name, _} = local <- locals,
            [_, parent] <- [Regex.run(~r/\A(-.+\/[0-9]+)-fun-[0-9]+-\z/, Atom.to_string(name))],
            key = parents[parent],
            into: %{},
            do: {local, key}

      _ ->
        %{}
    end
  end

  defp functions(forms, files) do
    {_, functions} =
      Enum.reduce(forms, {false, %{}}, fn
        {:attribute, _, :file, {file, _}}, {_, acc} ->
          {file in files, acc}

        {:function, anno, name, arity, clauses}, {true, acc} ->
          {true, Map.put(acc, {name, arity}, {line(anno), clauses})}

        _, state ->
          state
      end)

    functions
  end

  defp add({key, kind, meta, clauses}, functions, acc) when kind in [:def, :defp] do
    with {line, forms} when is_integer(line) <- Map.get(functions, key),
         true <- user_line(meta) == line,
         true <- Enum.all?(clauses, &user_clause?/1) do
      %{
        definitions: Map.put(acc.definitions, key, line),
        calls: calls(forms, key, acc.calls),
        callbacks: callbacks(key, clauses, acc.callbacks)
      }
    else
      _ -> acc
    end
  end

  defp add(_, _, acc), do: acc

  defp user_clause?({meta, _, _, {:super, call, _}}) do
    user_line(meta) != nil and call[:default] != true
  end

  defp user_clause?({meta, _, _, _}), do: user_line(meta) != nil

  defp user_line(meta) do
    unless meta[:generated] || meta[:context] || meta[:file] || meta[:keep], do: meta[:line]
  end

  defp line(anno) do
    if not :erl_anno.generated(anno) and :erl_anno.file(anno) == :undefined and
         :erl_anno.line(anno) > 0,
       do: :erl_anno.line(anno)
  end

  defp calls({:call, anno, target, args}, key, acc) do
    n = line(anno)
    acc = if n, do: MapSet.put(acc, {key, n}), else: acc
    calls([target | args], key, acc)
  end

  defp calls(form, key, acc) when is_tuple(form), do: calls(Tuple.to_list(form), key, acc)

  defp calls(forms, key, acc) when is_list(forms),
    do: Enum.reduce(forms, acc, &calls(&1, key, &2))

  defp calls(_, _, acc), do: acc

  defp callbacks({:render, 1}, [{meta, _, _, _}], acc), do: Map.put(acc, :render, meta[:line])

  defp callbacks({:handle_event, 3}, clauses, acc) do
    if Enum.all?(clauses, fn {_, [head | _], _, _} -> is_binary(head) end) do
      Enum.reduce(clauses, acc, &literal_event/2)
    else
      acc
    end
  end

  defp callbacks(_, _, acc), do: acc

  defp literal_event({meta, [event | _], _, _}, events) do
    Map.update(events, event, meta[:line], fn _ -> nil end)
  end
end
