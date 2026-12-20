defmodule GoodBase.Search.Indexing.Chunker do
  @moduledoc """
  Ordered passages with half-open UTF-8 byte offsets. Windows count estimated
  tokens (up to 12 letters/digits or one punctuation mark), not model tokens.
  Paragraph boundaries take precedence over overlap. Windows never cross sections.
  """
  @modes [:auto, :none, :whole, :markdown, :paragraph, :tokens]
  @heading ~r/^(\#{1,6})[ \t]+(.+?)[ \t#]*\r?$/mu
  @token ~r/[\p{L}\p{N}\p{M}]{1,12}|[^\s]/u

  @doc false
  def validate!(setting) do
    {mode, opts} = unpack(setting)

    if mode in @modes do
      validate_window!(opts)
    else
      unless is_atom(mode) and Code.ensure_loaded?(mode) and function_exported?(mode, :chunk, 2),
        do: raise(ArgumentError, "expected a GoodBase.Search.Chunker module")
    end

    setting
  end

  defp validate_window!(opts) do
    Keyword.validate!(opts, [:max_tokens, :overlap, :include_headings])
    size = Keyword.get(opts, :max_tokens, 512)
    overlap = Keyword.get(opts, :overlap, 0)

    unless is_integer(size) and size > 0 and is_integer(overlap) and overlap >= 0 and
             overlap < size and is_boolean(Keyword.get(opts, :include_headings, true)),
           do: raise(ArgumentError, "invalid chunking window")
  end

  defp unpack({mode, opts}), do: {mode, opts}
  defp unpack(mode), do: {mode, []}

  defp window(opts) do
    size = Keyword.get(opts, :max_tokens, 512)
    {size, Keyword.get_lazy(opts, :overlap, fn -> div(size, 8) end)}
  end

  @doc "Splits declared retrieval content; custom callbacks may supply their own offsets."
  def chunk(text, setting, format \\ nil) do
    {mode, opts} = unpack(setting)

    mode =
      case {mode, format} do
        {:auto, nil} -> if Regex.match?(@heading, text), do: :markdown, else: :paragraph
        {:auto, "markdown"} -> :markdown
        {kind, "text"} when kind in [:markdown, :auto] -> :paragraph
        _ -> mode
      end

    split(text, mode, opts)
    |> Enum.reject(&(String.trim(&1.text) == ""))
    |> Enum.with_index(fn chunk, position ->
      chunk
      |> Map.put_new(:section, nil)
      |> Map.merge(%{position: position, tokens: length(Regex.scan(@token, chunk.text))})
    end)
  end

  defp split(text, mode, opts) when mode not in @modes, do: mode.chunk(text, opts)

  defp split(text, mode, opts) do
    sections = if mode == :markdown, do: sections(text, opts), else: [{nil, 0, byte_size(text)}]

    for {section, start, stop} <- sections,
        slice = binary_part(text, start, stop - start),
        {a, b} <- bounds(slice, mode, opts) do
      %{section: section, start: start + a, end: start + b, text: binary_part(slice, a, b - a)}
    end
  end

  defp sections(text, opts) do
    headings = Regex.scan(@heading, text, return: :index)

    {starts, _} =
      Enum.map_reduce(headings, [], fn [{at, size}, {_, level}, {offset, len}], parents ->
        path =
          Enum.take_while(parents, fn {depth, _} -> depth < level end) ++
            [{level, binary_part(text, offset, len)}]

        start = if Keyword.get(opts, :include_headings, true), do: at, else: at + size
        {{Enum.map_join(path, " / ", &elem(&1, 1)), start}, path}
      end)

    stops = Enum.map(headings, fn [{at, _} | _] -> at end) ++ [byte_size(text)]

    Enum.zip_with([{nil, 0} | starts], stops, fn {section, start}, stop ->
      {section, start, stop}
    end)
  end

  defp bounds(text, mode, _) when mode in [:whole, :none] do
    trimmed = String.trim_leading(text)
    offset = byte_size(text) - byte_size(trimmed)
    [{offset, offset + byte_size(String.trim_trailing(trimmed))}]
  end

  defp bounds(text, mode, opts) do
    {size, overlap} = window(opts)
    tokens = Regex.scan(@token, text, return: :index) |> Enum.map(&hd/1) |> List.to_tuple()
    windows(tokens, 0, size, overlap, mode, text)
  end

  defp windows(tokens, i, _, _, _, _) when i >= tuple_size(tokens), do: []

  defp windows(tokens, i, size, overlap, mode, text) do
    last = min(i + size, tuple_size(tokens))

    boundary =
      if mode != :tokens and last < tuple_size(tokens) do
        Enum.find(last..(i + 1)//-1, fn j ->
          {at, len} = elem(tokens, j - 1)
          gap = binary_part(text, at + len, elem(elem(tokens, j), 0) - at - len)
          Regex.match?(~r/\n[ \t\r]*\n/, gap)
        end)
      end

    {at, len} = elem(tokens, (boundary || last) - 1)
    next = boundary || if(last == tuple_size(tokens), do: last, else: last - overlap)
    [{elem(elem(tokens, i), 0), at + len} | windows(tokens, next, size, overlap, mode, text)]
  end
end
