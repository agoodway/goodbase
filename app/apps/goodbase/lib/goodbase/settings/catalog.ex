defmodule GoodBase.Settings.Catalog do
  @moduledoc """
  The settings catalog: the upstream sources, any optional-app sources listed
  in `config :goodbase, :extra_settings_sources` (keyword map, so optional apps
  and user config merge without clobbering each other), followed by any user-app
  source modules listed in `config :goodbase, GoodBase.Settings, sources: [...]`.

  Config is read on every call so the catalog works where no user app is
  started. Keys are additive: an override names its setting by key, so a key
  is never renamed. An override whose key left the catalog is ignored.
  """

  alias GoodBase.CatalogContributions
  alias GoodBase.Settings.Setting

  @upstream_sources [
    GoodBase.Settings.Sources.Brand,
    GoodBase.Settings.Sources.Auth,
    GoodBase.Settings.Sources.DebugLog,
    GoodBase.Settings.Sources.RateLimit,
    GoodBase.Settings.Sources.Cache,
    GoodBase.Settings.Sources.Oauth,
    GoodBase.Settings.Sources.Storage,
    GoodBase.Settings.Sources.Setup
  ]
  @key_format ~r/\A[a-z][a-z0-9_]{0,62}:[a-z][a-z0-9_]{0,62}\z/
  @types [:boolean, :integer, :string, :float, :json, :textarea, :secret]

  @doc "The upstream, optional-app, and configured sources, in display order."
  @spec sources() :: [module()]
  def sources,
    do: @upstream_sources ++ legacy_sources() ++ CatalogContributions.entries("settings.sources")

  defp legacy_sources, do: extra_sources() ++ configured_sources()

  defp extra_sources do
    :goodbase
    |> Application.get_env(:extra_settings_sources, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
  end

  defp configured_sources do
    :goodbase
    |> Application.get_env(GoodBase.Settings, [])
    |> Keyword.get(:sources, [])
  end

  @doc "Settings grouped by source, in display order."
  @spec grouped() :: [{module(), [Setting.t()]}]
  def grouped, do: Enum.map(sources(), &{&1, &1.settings()})

  @doc "The setting with `key`, or `:error`."
  @spec fetch(term()) :: {:ok, Setting.t()} | :error
  def fetch(key) do
    case fetch_with_source(key) do
      {:ok, _source, setting} -> {:ok, setting}
      :error -> :error
    end
  end

  @doc "The `{source, setting}` pair for `key`, or `:error`."
  @spec fetch_with_source(term()) :: {:ok, module(), Setting.t()} | :error
  def fetch_with_source(key) do
    Enum.find_value(sources(), :error, fn source ->
      case Enum.find(source.settings(), &(&1.key == key)) do
        nil -> nil
        setting -> {:ok, source, setting}
      end
    end)
  end

  @doc "The setting with `key`. Raises `ArgumentError` for a key outside the catalog."
  @spec fetch!(String.t()) :: Setting.t()
  def fetch!(key) do
    case fetch(key) do
      {:ok, setting} -> setting
      :error -> raise ArgumentError, "unknown setting #{inspect(key)}"
    end
  end

  @doc """
  Checks the catalog. Raises `ArgumentError` on a configured upstream source,
  a module that is not a source, a duplicate or malformed key, a key without
  its source's prefix, an unknown type, or a default that is not a valid
  value of its type.
  """
  @spec validate!() :: :ok
  def validate! do
    case Enum.filter(
           legacy_sources() ++ CatalogContributions.entries("settings.sources"),
           &(&1 in @upstream_sources)
         ) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream settings sources are always present, remove #{inspect(dups)} " <>
                "from the configured sources"
    end

    CatalogContributions.validate!("settings.sources", @upstream_sources ++ legacy_sources())

    keys =
      for source <- sources(),
          :ok = validate_source!(source),
          setting <- source.settings() do
        validate_setting!(source, setting)
      end

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate setting #{inspect(dup)}"
    end
  end

  defp validate_source!(source) do
    with true <- is_atom(source),
         {:module, _} <- Code.ensure_loaded(source),
         true <- function_exported?(source, :key, 0),
         true <- function_exported?(source, :name, 0),
         true <- function_exported?(source, :settings, 0) do
      :ok
    else
      _ -> raise ArgumentError, "#{inspect(source)} is not a GoodBase.Settings.Source"
    end
  end

  defp validate_setting!(source, %Setting{key: key, type: type} = setting) do
    unless is_binary(key) and String.starts_with?(key, source.key() <> ":") and
             Regex.match?(@key_format, key) do
      raise ArgumentError,
            "setting #{inspect(key)} must be \"#{source.key()}:<name>\" in lowercase " <>
              "letters, digits and _ (#{inspect(source)})"
    end

    unless type in @types do
      raise ArgumentError,
            "setting #{inspect(key)} has type #{inspect(type)}, not one of #{inspect(@types)}"
    end

    case Setting.cast(setting, setting.default) do
      {:ok, _value} -> key
      {:error, message} -> raise ArgumentError, "setting #{inspect(key)} default #{message}"
    end
  end

  defp validate_setting!(source, other) do
    raise ArgumentError,
          "#{inspect(source)} returned #{inspect(other)}, not a GoodBase.Settings.Setting"
  end
end
