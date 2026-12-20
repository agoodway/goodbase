defmodule GoodBase.Authorization.Catalog do
  @moduledoc """
  The permission catalog: the upstream features (Members, Roles, Mcp, then Views),
  then any optional-app features listed in
  `config :goodbase, :extra_permission_features` (a keyword list, so optional
  apps and user config merge without clobbering each other; `key: false`
  removes one), followed by any feature modules listed in
  `config :goodbase, GoodBase.Authorization, features: [...]`. The configured
  list holds only a user app's own features; upstream features are always present.

  Legacy config is read on every call, including in migrations, release tasks
  and seeds. Installation contributions follow configured entries. Without
  a published hooks runtime, wrap code that needs them in
  `GoodBase.CatalogContributions.with_installation!/1` inside the migration
  or task itself.
  """

  alias GoodBase.Authorization.{Permission, Role, RoleTemplate}
  alias GoodBase.CatalogContributions
  alias GoodBase.DomainExtensions

  @default_roles [:admin, :member]
  @upstream_features [
    GoodBase.Authorization.Features.Members,
    GoodBase.Authorization.Features.Roles,
    GoodBase.Authorization.Features.Mcp,
    GoodBase.Authorization.Features.Views,
    GoodBase.Authorization.Features.Account,
    GoodBase.Authorization.Features.ServiceAccounts,
    GoodBase.Authorization.Features.Plugins,
    GoodBase.Authorization.Features.Plugin,
    GoodBase.Authorization.Features.Hooks,
    GoodBase.Authorization.Features.Files
  ]

  @doc "The upstream, optional-app, and configured features, in display order."
  @spec features() :: [module()]
  def features,
    do:
      @upstream_features ++
        legacy_features() ++ CatalogContributions.entries("authorization.features")

  defp legacy_features,
    do: extra_features() ++ configured_features() ++ DomainExtensions.native(:permission_feature)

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

  @doc "Additional seed roles in configuration order."
  @spec role_templates() :: [RoleTemplate.t()]
  def role_templates do
    Enum.map(legacy_roles() ++ contributed_roles(), &role_template!/1)
  end

  defp legacy_roles,
    do: DomainExtensions.entries(GoodBase.Authorization, :default_roles, :extra_default_roles)

  defp contributed_roles, do: CatalogContributions.entries("authorization.default_roles")

  defp role_template!(%RoleTemplate{} = template), do: template

  defp role_template!(%{key: _, name: _} = attrs) do
    struct!(RoleTemplate, attrs)
  rescue
    KeyError -> reraise ArgumentError.exception("invalid role template"), __STACKTRACE__
  end

  defp role_template!(_), do: raise(ArgumentError, "invalid role template")

  @doc "Role keys that may appear in a permission's defaults."
  @spec valid_default_role_keys() :: [atom()]
  def valid_default_role_keys, do: @default_roles ++ Enum.map(role_templates(), & &1.key)

  @doc "Names of the permissions a seeded role receives by default."
  @spec template(atom()) :: [String.t()]
  def template(role) do
    defaults =
      for {_feature, permissions} <- grouped(),
          p <- permissions,
          role in p.default_roles,
          do: p.name

    case Enum.find(role_templates(), &(&1.key == role)) do
      nil -> defaults
      template -> Enum.uniq(defaults ++ template.permissions)
    end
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
    case Enum.filter(
           legacy_features() ++ CatalogContributions.entries("authorization.features"),
           &(&1 in @upstream_features)
         ) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream features are always present, remove #{inspect(dups)} from the configured features"
    end

    CatalogContributions.validate!(
      "authorization.features",
      @upstream_features ++ legacy_features()
    )

    validate_roles!()
    names = Enum.reduce(features(), MapSet.new(), &validate_feature_permissions!/2)

    for role <- role_templates(), name <- role.permissions, not MapSet.member?(names, name) do
      raise ArgumentError, "unknown permission #{inspect(name)} for #{inspect(role.key)}"
    end

    :ok
  end

  defp validate_roles! do
    for entry <- contributed_roles(),
        role = role_template!(entry),
        {old, slot} <- Enum.with_index(legacy_roles()),
        role.key == role_template!(old).key do
      raise ArgumentError,
            "duplicate default role #{inspect(role.key)} from authorization.default_roles contribution and legacy slot #{slot}"
    end

    reserved = [:owner | @default_roles]

    Enum.reduce(role_templates(), {reserved, Enum.map(reserved, &to_string/1)}, fn
      %RoleTemplate{key: key, name: name, permissions: permissions} = template, {keys, names}
      when is_atom(key) and key not in [nil, true, false] and is_binary(name) and
             is_list(permissions) ->
        normalized = name |> String.trim() |> String.downcase()

        if key in keys or normalized in names or
             not Role.changeset(%Role{}, Map.take(template, [:name, :description])).valid? do
          raise ArgumentError, "invalid or duplicate default role #{inspect(key)}"
        end

        {[key | keys], [normalized | names]}

      _, _ ->
        raise ArgumentError, "invalid role template"
    end)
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

    case Enum.reject(roles, &(&1 in valid_default_role_keys())) do
      [] ->
        :ok

      bad ->
        raise ArgumentError,
              "permission #{inspect(name)} has unknown default roles #{inspect(bad)}"
    end
  end
end
