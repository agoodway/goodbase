defmodule GoodBase.EmailTemplates.Catalog do
  @moduledoc """
  The email template catalog: the upstream sources, any optional-app sources
  listed in `config :goodbase, :extra_email_template_sources` (keyword map, so
  optional apps and user config merge without clobbering each other), followed
  by any user-app source modules listed in
  `config :goodbase, GoodBase.EmailTemplates, sources: [...]`.

  Config is read on every call so the catalog works where no user app is
  started. Keys are additive: an override names its template by key, so a
  key is never renamed. An override whose key left the catalog is unused,
  and the admin screen lists it for deletion.
  """

  alias GoodBase.EmailTemplates.{Layout, Liquid, Template}

  @upstream_sources [
    GoodBase.EmailTemplates.Sources.Accounts,
    GoodBase.EmailTemplates.Sources.Notifications
  ]
  @key_format ~r/\A[a-z][a-z0-9_]{0,62}:[a-z][a-z0-9_]{0,62}\z/

  @doc "The upstream, optional-app, and configured sources, in display order."
  @spec sources() :: [module()]
  def sources, do: @upstream_sources ++ extra_sources() ++ configured_sources()

  defp extra_sources do
    :goodbase
    |> Application.get_env(:extra_email_template_sources, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
  end

  defp configured_sources do
    :goodbase
    |> Application.get_env(GoodBase.EmailTemplates, [])
    |> Keyword.get(:sources, [])
  end

  @doc "Templates grouped by source, in display order."
  @spec grouped() :: [{module(), [Template.t()]}]
  def grouped, do: Enum.map(sources(), &{&1, &1.templates()})

  @doc "Every template, in display order."
  @spec all() :: [Template.t()]
  def all, do: Enum.flat_map(grouped(), &elem(&1, 1))

  @doc "The template with `key`, or `:error`."
  @spec fetch(term()) :: {:ok, Template.t()} | :error
  def fetch(key) do
    case Enum.find(all(), &(&1.key == key)) do
      nil -> :error
      template -> {:ok, template}
    end
  end

  @doc "The template with `key`. Raises `ArgumentError` for a key outside the catalog."
  @spec fetch!(String.t()) :: Template.t()
  def fetch!(key) do
    case fetch(key) do
      {:ok, template} -> template
      :error -> raise ArgumentError, "unknown email template #{inspect(key)}"
    end
  end

  @doc """
  Checks the catalog. Raises `ArgumentError` on a configured upstream source,
  a module that is not a source, a duplicate or malformed key, a key without
  its source's prefix, missing defaults, or a default that does not render
  against its sample in strict mode, or a default layout that does not
  render or output `{{ content }}`.
  """
  @spec validate!() :: :ok
  def validate! do
    case Enum.filter(extra_sources() ++ configured_sources(), &(&1 in @upstream_sources)) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream email template sources are always present, remove #{inspect(dups)} " <>
                "from the configured sources"
    end

    keys =
      for source <- sources(),
          :ok = validate_source!(source),
          template <- source.templates() do
        validate_template!(source, template)
        template.key
      end

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate email template #{inspect(dup)}"
    end

    validate_layout!()
  end

  defp validate_layout! do
    case Layout.error(Layout.default()) do
      nil -> :ok
      message -> raise ArgumentError, "the default email layout does not render: #{message}"
    end
  end

  defp validate_source!(source) do
    with true <- is_atom(source),
         {:module, _} <- Code.ensure_loaded(source),
         true <- function_exported?(source, :key, 0),
         true <- function_exported?(source, :name, 0),
         true <- function_exported?(source, :templates, 0) do
      :ok
    else
      _ -> raise ArgumentError, "#{inspect(source)} is not a GoodBase.EmailTemplates.Source"
    end
  end

  defp validate_template!(source, %Template{key: key} = template) do
    unless is_binary(key) and String.starts_with?(key, source.key() <> ":") and
             Regex.match?(@key_format, key) do
      raise ArgumentError,
            "email template #{inspect(key)} must be \"#{source.key()}:<name>\" in lowercase " <>
              "letters, digits and _ (#{inspect(source)})"
    end

    unless shaped?(template) do
      raise ArgumentError,
            "email template #{inspect(key)} needs a sample map and subject and text_body defaults"
    end

    Enum.each(Template.parts(), &validate_default!(template, &1))
  end

  defp validate_template!(source, other) do
    raise ArgumentError,
          "#{inspect(source)} returned #{inspect(other)}, not a GoodBase.EmailTemplates.Template"
  end

  defp shaped?(%Template{sample: sample, defaults: defaults}) do
    is_map(sample) and is_map(defaults) and is_binary(defaults[:subject]) and
      is_binary(defaults[:text_body]) and
      (is_nil(defaults[:html_body]) or is_binary(defaults[:html_body]))
  end

  defp validate_default!(template, part) do
    with source when is_binary(source) <- template.defaults[part],
         {:error, _code, message} <-
           Liquid.render(source, template.sample, strict: true, html: part == :html_body) do
      raise ArgumentError,
            "the default #{part} of email template #{inspect(template.key)} does not render " <>
              "against its sample: #{message}"
    end
  end
end
