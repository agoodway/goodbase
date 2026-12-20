defmodule GoodBase.DebugLog.Sanitizer do
  @moduledoc """
  Turns any term into a bounded value that JSON and PostgreSQL `jsonb` accept.

  Every entry's `data` goes through here, whichever handler produced it.
  Telemetry metadata holds structs, pids, connections and tokens, so the
  result is safe to store without the producer having thought about it:

    * maps and keyword lists become maps with string keys
    * the value under a key that contains a redacted key (ignoring case) is
      replaced with `"[REDACTED]"`
    * API keys and client secrets this app issues are replaced wherever they
      appear in a string
    * `Plug.Conn` and `Phoenix.LiveView.Socket` become a placeholder
    * other terms JSON cannot hold become strings or lists
    * long strings, long lists, deep nesting and values with more than
      10,000 parts in all are cut with a marker
  """

  alias GoodBase.Credentials

  @max_string_bytes 4096
  @max_list_items 100
  @max_depth 8
  @max_nodes 10_000

  @redacted "[REDACTED]"
  @truncated "[TRUNCATED]"
  @too_deep "[DEPTH]"

  @placeholders [Plug.Conn, Phoenix.LiveView.Socket]
  @stringified [DateTime, NaiveDateTime, Date, Time, Decimal, URI]

  @type json_safe ::
          nil | boolean() | number() | String.t() | [json_safe()] | %{String.t() => json_safe()}

  @doc """
  Converts `term` to a JSON-safe value, redacting values under `redact_keys`.

  `redact_keys` are matched as substrings of each map, struct and keyword
  key, and of the first element of a two-element tuple (the shape of an HTTP
  header). Case, hyphens and underscores are ignored, so `"api_key"` also
  matches `"X-Api-Key"` and `"apikey"`.
  """
  @spec sanitize(term(), [String.t()]) :: json_safe()
  def sanitize(term, redact_keys) when is_list(redact_keys) do
    keys = redact_keys |> Enum.map(&normalize/1) |> Enum.reject(&(&1 == ""))
    {value, _budget} = convert(term, keys, 0, @max_nodes)
    value
  end

  # `budget` is how many more values may be converted. It bounds the work one
  # event can cost the process that emitted it, whatever the event carries.
  defp convert(_term, _keys, _depth, budget) when budget <= 0, do: {@truncated, 0}
  defp convert(term, keys, depth, budget), do: convert_term(term, keys, depth, budget - 1)

  defp convert_term(nil, _keys, _depth, budget), do: {nil, budget}

  defp convert_term(boolean, _keys, _depth, budget) when is_boolean(boolean),
    do: {boolean, budget}

  defp convert_term(atom, _keys, _depth, budget) when is_atom(atom),
    do: {atom |> Atom.to_string() |> string(), budget}

  defp convert_term(number, _keys, _depth, budget) when is_number(number), do: {number, budget}

  defp convert_term(binary, _keys, _depth, budget) when is_binary(binary),
    do: {string(binary), budget}

  defp convert_term(%{__struct__: module}, _keys, _depth, budget) when module in @placeholders,
    do: {"[#{inspect(module)}]", budget}

  defp convert_term(%{__struct__: module} = struct, _keys, _depth, budget)
       when module in @stringified,
       do: {struct |> to_string() |> string(), budget}

  defp convert_term(container, _keys, depth, budget)
       when depth >= @max_depth and
              (is_map(container) or is_list(container) or is_tuple(container)),
       do: {@too_deep, budget}

  defp convert_term(%{__struct__: module, __exception__: true} = exception, _keys, _depth, budget) do
    {%{"exception" => inspect(module), "message" => exception_message(exception)}, budget}
  end

  defp convert_term(%{__struct__: module} = struct, keys, depth, budget) do
    {map, budget} = struct |> Map.from_struct() |> pairs(keys, depth, budget)
    {Map.put(map, "__struct__", inspect(module)), budget}
  end

  defp convert_term(map, keys, depth, budget) when is_map(map),
    do: pairs(map, keys, depth, budget)

  defp convert_term(list, keys, depth, budget) when is_list(list) do
    cond do
      List.improper?(list) -> {list |> inspect(limit: @max_list_items) |> string(), budget}
      list != [] and Keyword.keyword?(list) -> pairs(list, keys, depth, budget)
      true -> items(list, keys, depth, budget)
    end
  end

  # A pair such as an HTTP header: {"authorization", "Bearer ..."}.
  defp convert_term({name, _value} = pair, keys, depth, budget)
       when is_binary(name) or (is_atom(name) and not is_nil(name) and not is_boolean(name)) do
    name = key(name)

    if redact?(name, keys),
      do: {[name, @redacted], budget},
      else: pair |> Tuple.to_list() |> items(keys, depth, budget)
  end

  defp convert_term(tuple, keys, depth, budget) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> items(keys, depth, budget)

  # Pids, references, ports, functions and non-binary bitstrings.
  defp convert_term(other, _keys, _depth, budget), do: {other |> inspect() |> string(), budget}

  defp pairs(enumerable, keys, depth, budget) do
    Enum.reduce_while(enumerable, {%{}, budget}, fn
      _pair, {map, budget} when budget <= 0 ->
        {:halt, {Map.put(map, @truncated, true), 0}}

      {key, value}, {map, budget} ->
        key = key(key)

        {value, budget} =
          if redact?(key, keys),
            do: {@redacted, budget - 1},
            else: convert(value, keys, depth + 1, budget)

        {:cont, {Map.put(map, key, value), budget}}
    end)
  end

  defp items(list, keys, depth, budget) do
    {kept, rest} = Enum.split(list, @max_list_items)

    {converted, budget, cut?} =
      Enum.reduce_while(kept, {[], budget, rest != []}, fn
        _item, {acc, budget, _cut?} when budget <= 0 ->
          {:halt, {acc, 0, true}}

        item, {acc, budget, cut?} ->
          {value, budget} = convert(item, keys, depth + 1, budget)
          {:cont, {[value | acc], budget, cut?}}
      end)

    converted = if cut?, do: [@truncated | converted], else: converted
    {Enum.reverse(converted), budget}
  end

  defp key(key) when is_binary(key), do: string(key)
  defp key(key) when is_atom(key), do: key |> Atom.to_string() |> string()
  defp key(key), do: key |> inspect() |> string()

  defp redact?(_key, []), do: false

  defp redact?(key, keys) do
    key = normalize(key)
    Enum.any?(keys, &String.contains?(key, &1))
  end

  defp normalize(key), do: key |> String.downcase() |> String.replace(["-", "_"], "")

  defp exception_message(exception) do
    exception |> Exception.message() |> string()
  rescue
    _error -> "(message unavailable)"
  end

  defp string(binary) when byte_size(binary) > @max_string_bytes do
    head = binary_part(binary, 0, @max_string_bytes)

    case whole_characters(head, 0) do
      {:ok, text} -> clean(text) <> @truncated
      :error -> head |> bytes() |> string()
    end
  end

  defp string(binary) do
    if String.valid?(binary),
      do: clean(binary),
      else: binary |> bytes() |> string()
  end

  # Once inspected as numbers, a secret no longer looks like one.
  defp bytes(binary), do: binary |> scrub() |> inspect(limit: @max_string_bytes)

  defp clean(text), do: text |> String.replace(<<0>>, "") |> scrub()
  defp scrub(text), do: Credentials.scrub(text, @redacted)

  # The cut can land inside a multi-byte character, which leaves at most
  # three stray bytes at the end. More than that and the text was not UTF-8.
  defp whole_characters(_binary, dropped) when dropped > 3, do: :error

  defp whole_characters(binary, dropped) do
    text = binary_part(binary, 0, byte_size(binary) - dropped)
    if String.valid?(text), do: {:ok, text}, else: whole_characters(binary, dropped + 1)
  end
end
