defmodule GoodBase.Authorization.Catalog do
  @moduledoc """
  The permission catalog: the upstream features (Members, Roles, Mcp, ApiKeys, then Views),
  then any optional-app features listed in
  `config :goodbase, :extra_permission_features` (a keyword list, so optional
  apps and user config merge without clobbering each other; `key: false`
  removes one), followed by any feature modules listed in
  `config :goodbase, GoodBase.Authorization, features: [...]`. The configured
  list holds only a user app's own features; upstream features are always present.

  Config is read on every call so the catalog works where no user app is
  started (migrations, release tasks, seeds).
  """

  alias GoodBase.Authorization.Permission

  @default_roles [:admin, :member]
  @upstream_features [
    GoodBase.Authorization.Features.Members,
    GoodBase.Authorization.Features.Roles,
    GoodBase.Authorization.Features.Mcp,
    GoodBase.Authorization.Features.ApiKeys,
    GoodBase.Authorization.Features.Views,
    GoodBase.Authorization.Features.Account,
    GoodBase.Authorization.Features.Files
  ]

  @doc "The upstream features followed by the configured ones, in display order."
  @spec features() :: [module()]
  def features, do: @upstream_features ++ extra_features() ++ configured_features()

  defp extra_features do
    :goodbase
    |> Application.get_env(:extra_permission_features, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
  end

  defp configured_features do
    :goodbase
    |> Application.get_env(GoodBase.Authorization, [])
    |> Keyword.get(:features, [])
  end

  @doc "Permissions grouped by feature, in config order."
  @spec grouped() :: [{module(), [Permission.t()]}]
  def grouped, do: Enum.map(features(), &{&1, &1.permissions()})

  @doc "All permission names in the catalog."
  @spec names() :: MapSet.t(String.t())
  def names do
    for {_feature, permissions} <- grouped(), p <- permissions, into: MapSet.new(), do: p.name
  end

  @doc "Names of the permissions a seeded role receives by default."
  @spec template(:admin | :member) :: [String.t()]
  def template(role) when role in @default_roles do
    for {_feature, permissions} <- grouped(),
        p <- permissions,
        role in p.default_roles,
        do: p.name
  end

  @doc """
  Returns `name` if it is in the catalog, otherwise raises `ArgumentError`.
  """
  @spec fetch!(String.t()) :: String.t()
  def fetch!(name) do
    if MapSet.member?(names(), name) do
      name
    else
      raise ArgumentError, "unknown permission #{inspect(name)}"
    end
  end

  @doc """
  Checks the catalog. Raises `ArgumentError` on a configured module that is an
  upstream feature (listed twice), a module that is not a
  feature, a duplicate name, a name without its feature's prefix, or an unknown
  default role.
  """
  @spec validate!() :: :ok
  def validate! do
    case Enum.filter(extra_features() ++ configured_features(), &(&1 in @upstream_features)) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream features are always present, remove #{inspect(dups)} from the configured features"
    end

    _seen = Enum.reduce(features(), MapSet.new(), &validate_feature_permissions!/2)
    :ok
  end

  defp validate_feature_permissions!(feature, seen) do
    validate_feature!(feature)
    key = feature.key()

    Enum.reduce(feature.permissions(), seen, fn %Permission{} = p, seen ->
      validate_permission!(feature, key, p)

      if MapSet.member?(seen, p.name) do
        raise ArgumentError, "duplicate permission #{inspect(p.name)}"
      end

      MapSet.put(seen, p.name)
    end)
  end

  defp validate_feature!(feature) do
    with true <- is_atom(feature),
         {:module, _} <- Code.ensure_loaded(feature),
         true <- function_exported?(feature, :key, 0),
         true <- function_exported?(feature, :name, 0),
         true <- function_exported?(feature, :permissions, 0) do
      :ok
    else
      _ -> raise ArgumentError, "#{inspect(feature)} is not a GoodBase.Authorization.Feature"
    end
  end

  defp validate_permission!(feature, key, %Permission{name: name, default_roles: roles}) do
    unless String.starts_with?(name, key <> ":") do
      raise ArgumentError,
            "permission #{inspect(name)} must start with #{inspect(key <> ":")} (#{inspect(feature)})"
    end

    case Enum.reject(roles, &(&1 in @default_roles)) do
      [] ->
        :ok

      bad ->
        raise ArgumentError,
              "permission #{inspect(name)} has unknown default roles #{inspect(bad)}"
    end
  end
end
