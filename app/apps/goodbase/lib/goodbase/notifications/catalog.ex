defmodule GoodBase.Notifications.Catalog do
  @moduledoc """
  The notification kind catalog: the upstream sources, any optional-app sources
  listed in `config :goodbase, :extra_notification_sources` (keyword map, so
  optional apps and user config merge without clobbering each other), followed
  by any user-app source modules listed in
  `config :goodbase, GoodBase.Notifications, sources: [...]`.

  Config is read on every call so the catalog works where no user app is
  started (migrations, release tasks, seeds).

  Kinds are additive: stored notifications and preferences name them, so a
  kind is never renamed. Rows of a kind that left the catalog are ignored
  and deleted by retention.
  """

  alias GoodBase.Authorization.Catalog, as: PermissionCatalog
  alias GoodBase.Notifications.Kind

  @upstream_sources [GoodBase.Notifications.Sources.Members]
  @channels [:in_app, :email]
  @deliveries %{in_app: [:immediate, :off], email: [:immediate, :digest, :off]}
  @name_format ~r/\A[a-z][a-z0-9_]{0,62}:[a-z][a-z0-9_]{0,62}\z/

  @doc "The upstream, optional-app, and configured sources, in display order."
  @spec sources() :: [module()]
  def sources, do: @upstream_sources ++ extra_sources() ++ configured_sources()

  defp extra_sources do
    :goodbase
    |> Application.get_env(:extra_notification_sources, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
  end

  defp configured_sources do
    :goodbase
    |> Application.get_env(GoodBase.Notifications, [])
    |> Keyword.get(:sources, [])
  end

  @doc "Kinds grouped by source, in display order."
  @spec grouped() :: [{module(), [Kind.t()]}]
  def grouped, do: Enum.map(sources(), &{&1, &1.kinds()})

  @doc "Every kind, in display order."
  @spec all() :: [Kind.t()]
  def all, do: Enum.flat_map(grouped(), &elem(&1, 1))

  @doc "Every kind name."
  @spec names() :: MapSet.t(String.t())
  def names, do: MapSet.new(all(), & &1.name)

  @doc "True for the name of a kind in the catalog."
  @spec kind?(term()) :: boolean()
  def kind?(name), do: is_binary(name) and MapSet.member?(names(), name)

  @doc "The kind named `name`, or `:error`."
  @spec fetch(term()) :: {:ok, Kind.t()} | :error
  def fetch(name) do
    case Enum.find(all(), &(&1.name == name)) do
      nil -> :error
      kind -> {:ok, kind}
    end
  end

  @doc "The kind named `name`. Raises `ArgumentError` for a name outside the catalog."
  @spec fetch!(String.t()) :: Kind.t()
  def fetch!(name) do
    case fetch(name) do
      {:ok, kind} -> kind
      :error -> raise ArgumentError, "unknown notification kind #{inspect(name)}"
    end
  end

  @doc "The source that declares the kind named `name`, or `nil`."
  @spec source_for(String.t()) :: module() | nil
  def source_for(name) do
    Enum.find_value(grouped(), fn {source, kinds} ->
      if Enum.any?(kinds, &(&1.name == name)), do: source
    end)
  end

  @doc "The channels, in order."
  @spec channels() :: [Kind.channel()]
  def channels, do: @channels

  @doc "The deliveries `channel` allows."
  @spec deliveries(Kind.channel()) :: [Kind.delivery()]
  def deliveries(channel), do: Map.fetch!(@deliveries, channel)

  @doc """
  Checks the catalog. Raises `ArgumentError` on a configured upstream source,
  a module that is not a source, a duplicate name, a malformed name or one
  without its source's prefix, a permission outside the permission catalog,
  or a default the channel does not allow.
  """
  @spec validate!() :: :ok
  def validate! do
    case Enum.filter(extra_sources() ++ configured_sources(), &(&1 in @upstream_sources)) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream notification sources are always present, remove #{inspect(dups)} " <>
                "from the configured sources"
    end

    permissions = PermissionCatalog.names()

    Enum.each(sources(), &validate_source!/1)

    kinds =
      for source <- sources(), kind <- source.kinds() do
        validate_kind!(source, source.key(), kind, permissions)
        kind.name
      end

    case kinds -- Enum.uniq(kinds) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate notification kind #{inspect(dup)}"
    end
  end

  defp validate_source!(source) do
    with true <- is_atom(source),
         {:module, _} <- Code.ensure_loaded(source),
         true <- function_exported?(source, :key, 0),
         true <- function_exported?(source, :name, 0),
         true <- function_exported?(source, :kinds, 0),
         true <- function_exported?(source, :render, 2) do
      :ok
    else
      _ -> raise ArgumentError, "#{inspect(source)} is not a GoodBase.Notifications.Source"
    end
  end

  defp validate_kind!(source, key, %Kind{name: name} = kind, permissions) do
    unless is_binary(name) and String.starts_with?(name, key <> ":") and
             Regex.match?(@name_format, name) do
      raise ArgumentError,
            "notification kind #{inspect(name)} must be \"#{key}:<name>\" in lowercase " <>
              "letters, digits and _ (#{inspect(source)})"
    end

    if kind.permission && not MapSet.member?(permissions, kind.permission) do
      raise ArgumentError,
            "notification kind #{inspect(name)} names unknown permission #{inspect(kind.permission)}"
    end

    valid_defaults? =
      is_map(kind.defaults) and Map.keys(kind.defaults) |> Enum.sort() == Enum.sort(@channels) and
        Enum.all?(@channels, &(kind.defaults[&1] in deliveries(&1)))

    unless valid_defaults? do
      raise ArgumentError,
            "notification kind #{inspect(name)} has invalid defaults #{inspect(kind.defaults)}"
    end

    :ok
  end

  defp validate_kind!(source, _key, other, _permissions) do
    raise ArgumentError,
          "#{inspect(source)} returned #{inspect(other)}, not a GoodBase.Notifications.Kind"
  end
end
