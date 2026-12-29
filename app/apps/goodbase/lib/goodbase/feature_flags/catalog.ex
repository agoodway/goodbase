defmodule GoodBase.FeatureFlags.Catalog do
  @moduledoc """
  Optional declarative catalog of feature flags registered in code.

  Composes optional-app sources listed in
  `config :goodbase, :extra_feature_flag_sources` (keyword map, skipping
  `nil`/`false`) followed by user-app sources listed in
  `config :goodbase, GoodBase.FeatureFlags, sources: [...]`.

  Validated at boot in `GoodBase.Application.start/2`. Definitions are strictly
  advisory and never implicitly enable a flag missing from Postgres.
  """

  alias GoodBase.CatalogContributions
  alias GoodBase.FeatureFlags.Definition

  @name_format ~r/\A[a-z][a-z0-9_]*\z/
  @max_name_length 60
  @max_description_length 500

  @doc "The optional-app and configured feature flag sources, in display order."
  @spec sources() :: [module()]
  def sources, do: legacy_sources() ++ CatalogContributions.entries("feature_flags.sources")

  defp legacy_sources, do: extra_sources() ++ configured_sources()

  defp extra_sources do
    :goodbase
    |> Application.get_env(:extra_feature_flag_sources, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
  end

  defp configured_sources do
    :goodbase
    |> Application.get_env(GoodBase.FeatureFlags, [])
    |> Keyword.get(:sources, [])
  end

  @doc "Whether at least one `GoodBase.FeatureFlags.Source` declares a flag."
  @spec configured?() :: boolean()
  def configured?, do: all() != []

  @doc "Every declared flag definition, stamped with its source name and sorted by flag name."
  @spec all() :: [Definition.t()]
  def all do
    sources()
    |> Enum.flat_map(fn source ->
      source_label = source.name() || source.key()
      Enum.map(source.flags(), &%{&1 | source: source_label})
    end)
    |> Enum.sort_by(& &1.name)
  end

  @doc "Fetches the declared definition for `name` (atom or string), or `:error`."
  @spec fetch(term()) :: {:ok, Definition.t()} | :error
  def fetch(name) when is_atom(name) and not is_nil(name), do: fetch(Atom.to_string(name))

  def fetch(name) when is_binary(name) do
    case Enum.find(all(), &(&1.name == name)) do
      %Definition{} = definition -> {:ok, definition}
      nil -> :error
    end
  end

  def fetch(_other), do: :error

  @doc """
  The description for a new flag named `name`: `given`, or when that is blank
  the one its catalog definition declares.
  """
  @spec description(term(), term()) :: term()
  def description(name, given) do
    blank? = is_nil(given) or (is_binary(given) and String.trim(given) == "")

    with true <- blank? and is_binary(name),
         {:ok, %Definition{description: description}} when is_binary(description) <-
           fetch(String.trim(name)) do
      description
    else
      _ -> given
    end
  end

  @doc """
  Checks the catalog. Raises `ArgumentError` on an invalid source module,
  duplicate source keys, malformed or duplicate flag names, overly long
  descriptions, or non-`Date` `sunset_on` values.
  """
  @spec validate!() :: :ok
  def validate! do
    CatalogContributions.validate!("feature_flags.sources", legacy_sources())
    registered = sources()
    Enum.each(registered, &validate_source!/1)
    validate_unique_source_keys!(registered)

    names =
      for source <- registered, definition <- source.flags() do
        validate_definition!(source, definition)
      end

    case names -- Enum.uniq(names) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate feature flag definition #{inspect(dup)}"
    end
  end

  defp validate_source!(source) do
    with true <- is_atom(source),
         {:module, _} <- Code.ensure_loaded(source),
         true <- function_exported?(source, :key, 0),
         true <- function_exported?(source, :name, 0),
         true <- function_exported?(source, :flags, 0),
         key when is_binary(key) <- source.key(),
         true <- String.trim(key) != "" do
      :ok
    else
      _ -> raise ArgumentError, "#{inspect(source)} is not a GoodBase.FeatureFlags.Source"
    end
  end

  defp validate_unique_source_keys!(registered) do
    keys = Enum.map(registered, & &1.key())

    case keys -- Enum.uniq(keys) do
      [] ->
        :ok

      [dup | _] ->
        raise ArgumentError, "duplicate feature flag source key #{inspect(dup)}"
    end
  end

  defp validate_definition!(source, %Definition{
         name: name,
         description: description,
         sunset_on: sunset_on
       }) do
    validate_name!(source, name)
    validate_description!(source, name, description)
    validate_sunset_on!(source, name, sunset_on)
    name
  end

  defp validate_definition!(source, other) do
    raise ArgumentError,
          "#{inspect(source)} returned #{inspect(other)}, not a GoodBase.FeatureFlags.Definition"
  end

  defp validate_name!(source, name) do
    valid? =
      is_binary(name) and byte_size(name) <= @max_name_length and Regex.match?(@name_format, name)

    unless valid? do
      raise ArgumentError,
            "feature flag definition name #{inspect(name)} must match #{inspect(@name_format)} " <>
              "and be at most #{@max_name_length} characters (#{inspect(source)})"
    end
  end

  defp validate_description!(_source, _name, nil), do: :ok

  defp validate_description!(source, name, description) when is_binary(description) do
    if String.length(description) <= @max_description_length do
      :ok
    else
      raise ArgumentError,
            "feature flag #{inspect(name)} description exceeds #{@max_description_length} characters (#{inspect(source)})"
    end
  end

  defp validate_description!(source, name, other) do
    raise ArgumentError,
          "feature flag #{inspect(name)} description must be a string or nil, got #{inspect(other)} (#{inspect(source)})"
  end

  defp validate_sunset_on!(_source, _name, nil), do: :ok
  defp validate_sunset_on!(_source, _name, %Date{}), do: :ok

  defp validate_sunset_on!(source, name, other) do
    raise ArgumentError,
          "feature flag #{inspect(name)} sunset_on must be a Date or nil, got #{inspect(other)} (#{inspect(source)})"
  end
end
