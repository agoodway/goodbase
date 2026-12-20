defmodule GoodBase.Templates.Catalog do
  @moduledoc """
  The template and kind catalog.

  Combines upstream kinds (`"email"`, `"sms"`, `"component"`), optional-app
  kinds in `config :goodbase, :extra_template_kinds`, and user-app kinds in
  `config :goodbase, GoodBase.Templates, kinds: [...]`.

  Combines upstream template sources (`Accounts`, `Notifications`), optional-app
  sources in `config :goodbase, :extra_template_sources` (plus legacy
  `:extra_email_template_sources`), and user-app sources in
  `config :goodbase, GoodBase.Templates, sources: [...]` (plus legacy
  `config :goodbase, GoodBase.EmailTemplates, sources: [...]`).

  Legacy `GoodBase.EmailTemplates.Source` modules returning
  `%GoodBase.EmailTemplates.Template{}` are transparently adapted as `"email"`
  templates.
  """

  alias GoodBase.CatalogContributions
  alias GoodBase.EmailTemplates.Layout
  alias GoodBase.EmailTemplates.Template, as: LegacyEmailTemplate
  alias GoodBase.Templates.Kinds.{Component, Email, SMS}
  alias GoodBase.Templates.{Liquid, Part, Template}

  @upstream_kinds [Email, SMS, Component]

  @upstream_sources [
    GoodBase.EmailTemplates.Sources.Accounts,
    GoodBase.EmailTemplates.Sources.Notifications
  ]

  @kind_key_format ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @template_key_format ~r/\A[a-z][a-z0-9_]{0,62}:[a-z][a-z0-9_]{0,62}\z/
  @reserved_source_keys ["layout"]

  @doc "All registered kind modules in display order."
  @spec kinds() :: [module()]
  def kinds,
    do: @upstream_kinds ++ legacy_kinds() ++ CatalogContributions.entries("templates.kinds")

  @doc "Looks up a registered kind module by `key`."
  @spec fetch_kind(term()) :: {:ok, module()} | :error
  def fetch_kind(key) when is_binary(key) do
    case Enum.find(kinds(), &(&1.key() == key)) do
      nil -> :error
      kind -> {:ok, kind}
    end
  end

  def fetch_kind(_other), do: :error

  @doc "Looks up a registered kind module by `key`, raising `ArgumentError` if unknown."
  @spec fetch_kind!(String.t()) :: module()
  def fetch_kind!(key) do
    case fetch_kind(key) do
      {:ok, kind} -> kind
      :error -> raise ArgumentError, "unknown template kind #{inspect(key)}"
    end
  end

  defp legacy_kinds, do: extra_kinds() ++ configured_kinds()

  defp extra_kinds do
    :goodbase
    |> Application.get_env(:extra_template_kinds, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.flat_map(&List.wrap/1)
  end

  defp configured_kinds do
    :goodbase
    |> Application.get_env(GoodBase.Templates, [])
    |> Keyword.get(:kinds, [])
  end

  @doc "All registered template source modules in display order."
  @spec sources() :: [module()]
  def sources do
    (@upstream_sources ++ legacy_sources() ++ CatalogContributions.entries("templates.sources"))
    |> Enum.uniq()
  end

  @doc "Templates grouped by source, in display order, optionally filtered by `kind`."
  @spec grouped(keyword()) :: [{module(), [Template.t()]}]
  def grouped(opts \\ []) do
    kind_filter = Keyword.get(opts, :kind)

    Enum.map(sources(), fn source ->
      templates =
        source.templates()
        |> Enum.map(&normalize_template/1)
        |> maybe_filter_kind(kind_filter)

      {source, templates}
    end)
    |> Enum.reject(fn {_source, templates} -> kind_filter != nil and templates == [] end)
  end

  @doc "Every registered template in display order, optionally filtered by `kind`."
  @spec all(keyword()) :: [Template.t()]
  def all(opts \\ []), do: Enum.flat_map(grouped(opts), &elem(&1, 1))

  @doc "The template with `key`, or `:error`."
  @spec fetch(term()) :: {:ok, Template.t()} | :error
  def fetch(key) when is_binary(key) do
    case Enum.find(all(), &(&1.key == key)) do
      nil -> :error
      template -> {:ok, template}
    end
  end

  def fetch(_other), do: :error

  @doc "The template with `key`. Raises `ArgumentError` for a key outside the catalog."
  @spec fetch!(String.t()) :: Template.t()
  def fetch!(key) do
    case fetch(key) do
      {:ok, template} -> template
      :error -> raise ArgumentError, "unknown template #{inspect(key)}"
    end
  end

  @doc "Normalizes a legacy `%GoodBase.EmailTemplates.Template{}` into `%GoodBase.Templates.Template{}`."
  @spec normalize_template(Template.t() | LegacyEmailTemplate.t() | term()) ::
          Template.t() | term()
  def normalize_template(%Template{} = template), do: template

  def normalize_template(%LegacyEmailTemplate{} = legacy) do
    %Template{
      key: legacy.key,
      kind: "email",
      label: legacy.label,
      description: legacy.description,
      defaults: legacy.defaults,
      sample: legacy.sample,
      meta: %{}
    }
  end

  def normalize_template(other), do: other

  defp legacy_sources, do: extra_sources() ++ configured_sources()

  defp maybe_filter_kind(templates, nil), do: templates
  defp maybe_filter_kind(templates, kind), do: Enum.filter(templates, &(&1.kind == kind))

  defp extra_sources do
    read_extra(:extra_template_sources) ++ read_extra(:extra_email_template_sources)
  end

  defp read_extra(env_key) do
    :goodbase
    |> Application.get_env(env_key, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.flat_map(&List.wrap/1)
  end

  defp configured_sources do
    template_sources =
      :goodbase
      |> Application.get_env(GoodBase.Templates, [])
      |> Keyword.get(:sources, [])

    email_sources =
      :goodbase
      |> Application.get_env(GoodBase.EmailTemplates, [])
      |> Keyword.get(:sources, [])

    template_sources ++ email_sources
  end

  @doc """
  Checks the entire kind and template catalog at startup. Raises `ArgumentError`
  on misconfigured kinds, sources, duplicate/malformed keys, missing required
  defaults, kind-specific validation failures, a default that does not render
  against its sample in strict mode, or a broken default email layout.
  """
  @spec validate!() :: :ok
  def validate! do
    Liquid.validate_filters!()
    validate_kinds!()
    validate_sources!()
    validate_layout!()
  end

  defp validate_kinds! do
    case Enum.filter(
           legacy_kinds() ++ CatalogContributions.entries("templates.kinds"),
           &(&1 in @upstream_kinds)
         ) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream template kinds are always present, remove #{inspect(dups)} " <>
                "from the configured kinds"
    end

    CatalogContributions.validate!("templates.kinds", @upstream_kinds ++ legacy_kinds())

    kind_keys =
      for kind <- kinds() do
        validate_kind!(kind)
      end

    case kind_keys -- Enum.uniq(kind_keys) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate template kind #{inspect(dup)}"
    end
  end

  defp validate_kind!(kind) do
    with true <- is_atom(kind),
         {:module, _} <- Code.ensure_loaded(kind),
         true <- function_exported?(kind, :key, 0),
         true <- function_exported?(kind, :label, 0),
         true <- function_exported?(kind, :plural_label, 0),
         true <- function_exported?(kind, :parts, 1) do
      :ok
    else
      _ -> raise ArgumentError, "#{inspect(kind)} is not a GoodBase.Templates.Kind"
    end

    key = kind.key()

    unless is_binary(key) and Regex.match?(@kind_key_format, key) do
      raise ArgumentError,
            "template kind key #{inspect(key)} must be 1 to 32 lowercase letters, " <>
              "digits, or _ starting with a letter (#{inspect(kind)})"
    end

    validate_optional_mfa!(kind, :preview_component)
    validate_optional_mfa!(kind, :index_panel_component)

    key
  end

  defp validate_optional_mfa!(kind, callback) do
    if function_exported?(kind, callback, 0) do
      case apply(kind, callback, []) do
        nil ->
          :ok

        {mod, fun} when is_atom(mod) and is_atom(fun) ->
          :ok

        other ->
          raise ArgumentError,
                "template kind #{inspect(kind)} #{callback}/0 must return nil or {module, function}, got #{inspect(other)}"
      end
    end
  end

  defp validate_sources! do
    case Enum.filter(
           legacy_sources() ++ CatalogContributions.entries("templates.sources"),
           &(&1 in @upstream_sources)
         ) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream template sources are always present, remove #{inspect(dups)} " <>
                "from the configured sources"
    end

    CatalogContributions.validate!("templates.sources", @upstream_sources ++ legacy_sources())

    keys =
      for source <- sources(),
          :ok = validate_source!(source),
          raw_template <- source.templates() do
        template = normalize_template(raw_template)
        validate_template!(source, template)
        template.key
      end

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate template #{inspect(dup)}"
    end
  end

  defp validate_source!(source) do
    with true <- is_atom(source),
         {:module, _} <- Code.ensure_loaded(source),
         true <- function_exported?(source, :key, 0),
         true <- function_exported?(source, :name, 0),
         true <- function_exported?(source, :templates, 0) do
      key = source.key()

      if key in @reserved_source_keys do
        raise ArgumentError,
              "template source key #{inspect(key)} is reserved (#{inspect(source)})"
      end

      :ok
    else
      _ -> raise ArgumentError, "#{inspect(source)} is not a GoodBase.Templates.Source"
    end
  end

  defp validate_template!(source, %Template{key: key, kind: kind_key} = template) do
    unless is_boolean(template.account_scoped),
      do: raise(ArgumentError, "invalid account_scoped on #{key}")

    validate_template_key!(source, key)
    kind = fetch_validated_kind!(source, key, kind_key)
    validate_template_maps!(template)
    run_kind_validation!(kind, template)
    parts = fetch_validated_parts!(kind, template)
    Enum.each(parts, &validate_default!(template, &1))
  end

  defp validate_template!(source, other) do
    raise ArgumentError,
          "#{inspect(source)} returned #{inspect(other)}, not a GoodBase.Templates.Template"
  end

  defp validate_template_key!(source, key) do
    unless is_binary(key) and String.starts_with?(key, source.key() <> ":") and
             Regex.match?(@template_key_format, key) do
      raise ArgumentError,
            "template #{inspect(key)} must be \"#{source.key()}:<name>\" in lowercase " <>
              "letters, digits and _ (#{inspect(source)})"
    end
  end

  defp fetch_validated_kind!(source, key, kind_key) do
    case fetch_kind(kind_key) do
      {:ok, mod} ->
        mod

      :error ->
        raise ArgumentError,
              "template #{inspect(key)} names unknown kind #{inspect(kind_key)} (#{inspect(source)})"
    end
  end

  defp validate_template_maps!(%Template{key: key, sample: s, defaults: d, meta: m}) do
    unless is_map(s) and is_map(d) and is_map(m) do
      raise ArgumentError,
            "template #{inspect(key)} needs map values for sample, defaults, and meta"
    end
  end

  defp run_kind_validation!(kind, template) do
    if function_exported?(kind, :validate_template, 1) do
      case kind.validate_template(template) do
        :ok ->
          :ok

        {:error, message} ->
          raise ArgumentError, "template #{inspect(template.key)} is invalid: #{message}"
      end
    end
  end

  defp fetch_validated_parts!(kind, template) do
    parts = kind.parts(template)

    unless is_list(parts) and parts != [] and Enum.all?(parts, &match?(%Part{}, &1)) do
      raise ArgumentError,
            "template kind #{inspect(kind)} must return a non-empty list of %GoodBase.Templates.Part{}"
    end

    parts
  end

  defp validate_default!(template, %Part{name: part_name, required: required} = part) do
    value = Map.get(template.defaults, part_name)

    cond do
      is_nil(value) and required ->
        raise ArgumentError,
              "template #{inspect(template.key)} is missing required default #{inspect(part_name)}"

      not is_nil(value) and not is_binary(value) ->
        raise ArgumentError,
              "template #{inspect(template.key)} default #{inspect(part_name)} must be a string or nil"

      is_binary(value) ->
        opts = [strict: true, html: part.escape == :html]

        with {:ok, output} <- Liquid.render(value, template.sample, opts),
             {:ok, _validated} <- run_part_validator(part, output) do
          :ok
        else
          {:error, _code, message} ->
            raise ArgumentError,
                  "the default #{part_name} of template #{inspect(template.key)} does not render " <>
                    "against its sample: #{message}"
        end

      true ->
        :ok
    end
  end

  defp run_part_validator(%Part{validate: nil}, output), do: {:ok, output}
  defp run_part_validator(%Part{validate: fun}, output) when is_function(fun, 1), do: fun.(output)

  defp validate_layout! do
    case Layout.error(Layout.default()) do
      nil -> :ok
      message -> raise ArgumentError, "the default email layout does not render: #{message}"
    end
  end
end
