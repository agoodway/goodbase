defmodule GoodBase.EmailTemplates.Liquid do
  @moduledoc """
  Parses and renders email template Liquid with Solid.

  The `render` and `include` tags are refused when a template is parsed, so a
  template can only read the variables it is given. Each render runs in its
  own process, killed after 2 seconds or about 50 MB of heap, so a runaway
  loop in a template cannot hold up a mail job.

  An HTML part renders with every string in its variables HTML-escaped
  (`escape_values/1`). Variables are data (addresses, names, URLs), so a
  template has no reason to output one unescaped.
  """

  @tags Map.drop(Solid.Tag.default_tags(), ["render", "include"])
  @timeout 2_000
  @max_heap_words 6_250_000

  @typedoc """
  Why a render failed: `:invalid` (does not parse), `:render_error` (a
  filter failed, the output is not valid UTF-8 or holds control characters
  other than whitespace, or in strict mode a variable or filter is unknown),
  `:timeout`, or `:failed` (raised or hit the heap cap).
  """
  @type code :: :invalid | :render_error | :timeout | :failed

  @doc """
  Renders Liquid `source` with `variables` (a string-keyed map).

  ## Options

    * `:html` - HTML-escape every string in `variables` first.
    * `:raw` - variables added after escaping, output as they are (the
      layout's `content`, which is already rendered HTML).
    * `:strict` - fail on an unknown variable or filter, as saving does
      against a template's sample.
  """
  @spec render(String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, code(), String.t()}
  def render(source, variables, opts \\ []) when is_binary(source) and is_map(variables) do
    variables = if opts[:html], do: escape_values(variables), else: variables
    variables = Map.merge(variables, Keyword.get(opts, :raw, %{}))
    strict = Keyword.get(opts, :strict, false)
    isolate(fn -> parse_and_render(source, variables, strict) end)
  end

  defp parse_and_render(source, variables, strict) do
    with {:ok, template} <- parse(source) do
      case Solid.render(template, variables, strict_variables: strict, strict_filters: strict) do
        {:ok, iodata, []} -> iodata |> IO.iodata_to_binary() |> check_output()
        {:ok, _iodata, errors} -> {:error, :render_error, messages(errors)}
        {:error, errors, _partial} -> {:error, :render_error, messages(errors)}
      end
    end
  end

  defp parse(source) do
    case Solid.parse(source, tags: @tags) do
      {:ok, template} -> {:ok, template}
      {:error, error} -> {:error, :invalid, Exception.message(error)}
    end
  end

  # Filters such as base64_decode and url_decode can make raw bytes.
  defp check_output(output) do
    if String.valid?(output) and not Regex.match?(~r/[^\P{Cc}\t\n\r]/u, output),
      do: {:ok, output},
      else: {:error, :render_error, "renders invalid text (binary or control characters)"}
  end

  defp messages(errors), do: Enum.map_join(errors, "\n", &Exception.message/1)

  defp isolate(fun) do
    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false})

        result =
          try do
            fun.()
          catch
            _kind, _reason -> {:error, :failed, "could not be rendered"}
          end

        exit({:result, result})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:result, result}} -> result
      {:DOWN, ^ref, :process, ^pid, _reason} -> {:error, :failed, "used too much memory"}
    after
      @timeout ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
        end

        {:error, :timeout, "took longer than 2 seconds to render"}
    end
  end

  @doc "`value` with every string in it HTML-escaped, through maps and lists."
  @spec escape_values(term()) :: term()
  def escape_values(value) when is_binary(value), do: escape(value)
  def escape_values(list) when is_list(list), do: Enum.map(list, &escape_values/1)

  def escape_values(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, escape_values(value)} end)

  def escape_values(other), do: other

  @doc "HTML-escapes `&`, `<`, `>`, `\"` and `'` in `text`."
  @spec escape(String.t()) :: String.t()
  def escape(text) when is_binary(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end
end
