defmodule GoodBase.Templates.Liquid do
  @moduledoc """
  Parses and renders Liquid templates with Solid.

  The `render` and `include` tags are refused when a template is parsed, so a
  template can only read the variables it is given. Each render runs in its
  own process, killed after 2 seconds or about 50 MB of heap, so a runaway
  loop in a template cannot hold up a request, LiveView, or background job.

  For hot rendering paths (such as view components), parse once with `parse/1`,
  cache the `%Solid.Template{}`, and call `render_parsed/3`.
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
  Parses Liquid `source` into a `%Solid.Template{}`, refusing `render` and
  `include` tags.
  """
  @spec parse(String.t()) :: {:ok, Solid.Template.t()} | {:error, :invalid, String.t()}
  def parse(source) when is_binary(source) do
    case Solid.parse(source, tags: @tags) do
      {:ok, template} -> {:ok, template}
      {:error, error} -> {:error, :invalid, Exception.message(error)}
    end
  end

  @doc """
  Parses and renders Liquid `source` with `variables` (a string-keyed map).

  ## Options

    * `:html` - HTML-escape every string in `variables` first.
    * `:raw` - variables added after escaping, output as they are (such as a
      layout's `content` or a component slot marker).
    * `:strict` - fail on an unknown variable or filter, as saving does
      against a template's sample.
  """
  @spec render(String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, code(), String.t()}
  def render(source, variables, opts \\ []) when is_binary(source) and is_map(variables) do
    with {:ok, parsed} <- parse(source) do
      render_parsed(parsed, variables, opts)
    end
  end

  @doc """
  Renders a pre-parsed `%Solid.Template{}` with `variables` inside an isolated
  process with timeout and heap guards. Accepts the same options as `render/3`.
  """
  @spec render_parsed(Solid.Template.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, code(), String.t()}
  def render_parsed(%Solid.Template{} = template, variables, opts \\ [])
      when is_map(variables) do
    variables = if opts[:html], do: escape_values(variables), else: variables
    variables = Map.merge(variables, Keyword.get(opts, :raw, %{}))
    strict = Keyword.get(opts, :strict, false)
    modules = filters()
    isolate(fn -> do_render(template, variables, strict, modules) end)
  end

  @doc "Validates custom filter modules before serving templates."
  @spec validate_filters!() :: :ok
  def validate_filters! do
    GoodBase.CatalogContributions.validate!("templates.filters", legacy_filters())
    modules = filters()

    for mod <- modules do
      unless is_atom(mod) and Code.ensure_loaded?(mod) and function_exported?(mod, :__info__, 1),
        do: raise(ArgumentError, "invalid Liquid filter module")
    end

    GoodBase.Extensions.unique!(Enum.flat_map(modules, & &1.__info__(:functions)), :liquid_filter)
  end

  defp filters, do: legacy_filters() ++ GoodBase.CatalogContributions.entries("templates.filters")

  defp legacy_filters do
    GoodBase.Extensions.entries(:extra_template_filters) ++
      Keyword.get(Application.get_env(:goodbase, GoodBase.Templates, []), :custom_filters, [])
  end

  defp do_render(template, variables, strict, filters) do
    options = [strict_variables: strict, strict_filters: strict]

    options =
      if filters == [],
        do: options,
        else:
          Keyword.put(options, :custom_filters, fn name, args -> filter(filters, name, args) end)

    case Solid.render(template, variables, options) do
      {:ok, iodata, []} -> iodata |> IO.iodata_to_binary() |> check_output()
      {:ok, _iodata, errors} -> {:error, :render_error, messages(errors)}
      {:error, errors, _partial} -> {:error, :render_error, messages(errors)}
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

  defp matches?({fun, n}, name, arity), do: to_string(fun) == name and n == arity

  defp filter(filters, name, args) do
    Enum.find_value(filters, :error, fn mod ->
      case Enum.find(mod.__info__(:functions), &matches?(&1, name, length(args))) do
        nil -> nil
        {fun, _} -> {:ok, apply(mod, fun, args)}
      end
    end)
  end
end
