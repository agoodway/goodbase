defmodule GoodBase.Storage.Catalog do
  @moduledoc """
  Registry of `GoodBase.Storage.Uploader` modules: the upstream `General`
  uploader, any optional-app uploaders under `config :goodbase, :extra_storage_uploaders`,
  followed by user-app uploaders listed in `config :goodbase, GoodBase.Storage, uploaders: [...]`.

  Validated at application startup (`validate!/0`) so duplicate keys, malformed
  keys, and unknown permissions fail fast.
  """

  alias GoodBase.Authorization.Catalog, as: AuthCatalog
  alias GoodBase.CatalogContributions
  alias GoodBase.Storage.{Backend, Lifecycle}

  @upstream_uploaders [GoodBase.Storage.Uploaders.General]
  @key_format ~r/\A[a-z][a-z0-9_:]{0,62}\z/

  @doc "Returns all registered uploader modules in display order."
  @spec uploaders() :: [module()]
  def uploaders,
    do:
      @upstream_uploaders ++
        legacy_uploaders() ++ CatalogContributions.entries("storage.uploaders")

  @doc "Looks up an uploader by its string key or module."
  @spec fetch(String.t() | module()) :: {:ok, module()} | :error
  def fetch(key) when is_binary(key) do
    case Enum.find(uploaders(), &(&1.key() == key)) do
      nil -> :error
      mod -> {:ok, mod}
    end
  end

  def fetch(mod) when is_atom(mod) do
    if mod in uploaders(), do: {:ok, mod}, else: :error
  end

  def fetch(_other), do: :error

  @doc "Looks up an uploader by key or module, raising `ArgumentError` if unknown."
  @spec fetch!(String.t() | module()) :: module()
  def fetch!(key_or_mod) do
    case fetch(key_or_mod) do
      {:ok, mod} -> mod
      :error -> raise ArgumentError, "unknown storage uploader #{inspect(key_or_mod)}"
    end
  end

  @doc "Returns `{name, key}` options for filter dropdowns and selects."
  @spec options() :: [{String.t(), String.t()}]
  def options do
    Enum.map(uploaders(), fn mod -> {mod.name(), mod.key()} end)
  end

  @doc """
  Checks every registered uploader. Raises `ArgumentError` on duplicates,
  upstream re-registration, malformed keys, invalid visibility, or permissions
  outside `GoodBase.Authorization.Catalog`.
  """
  @spec validate!() :: :ok
  def validate! do
    Backend.validate!()
    Lifecycle.validate!()

    case Enum.filter(
           legacy_uploaders() ++ CatalogContributions.entries("storage.uploaders"),
           &(&1 in @upstream_uploaders)
         ) do
      [] ->
        :ok

      dups ->
        raise ArgumentError,
              "upstream storage uploaders are always present, remove #{inspect(dups)} " <>
                "from the configured uploaders"
    end

    CatalogContributions.validate!("storage.uploaders", @upstream_uploaders ++ legacy_uploaders())

    permission_names = AuthCatalog.names()

    keys =
      for mod <- uploaders() do
        validate_uploader!(mod, permission_names)
      end

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [dup | _] -> raise ArgumentError, "duplicate storage uploader #{inspect(dup)}"
    end
  end

  defp legacy_uploaders, do: extra_uploaders() ++ configured_uploaders()

  defp extra_uploaders do
    :goodbase
    |> Application.get_env(:extra_storage_uploaders, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [nil, false]))
  end

  defp configured_uploaders do
    :goodbase
    |> Application.get_env(GoodBase.Storage, [])
    |> Keyword.get(:uploaders, [])
  end

  defp validate_uploader!(mod, permission_names) do
    unless is_atom(mod) and match?({:module, _}, Code.ensure_loaded(mod)) and
             function_exported?(mod, :key, 0) and function_exported?(mod, :visibility, 0) and
             function_exported?(mod, :store, 1) do
      raise ArgumentError, "#{inspect(mod)} is not a GoodBase.Storage.Uploader"
    end

    key = mod.key()

    unless is_binary(key) and Regex.match?(@key_format, key) do
      raise ArgumentError,
            "storage uploader key #{inspect(key)} must match #{inspect(@key_format)} (#{inspect(mod)})"
    end

    visibility = mod.visibility()

    unless visibility in [:private, :public] do
      raise ArgumentError,
            "storage uploader #{inspect(key)} has invalid visibility #{inspect(visibility)}"
    end

    validate_permission!(mod, key, mod.permission(), permission_names)
    validate_permission!(mod, key, mod.read_permission(), permission_names)

    key
  end

  defp validate_permission!(_mod, _key, nil, _names), do: :ok
  defp validate_permission!(_mod, _key, :superadmin, _names), do: :ok

  defp validate_permission!(mod, key, perm, names) when is_binary(perm) do
    unless MapSet.member?(names, perm) do
      raise ArgumentError,
            "storage uploader #{inspect(key)} (#{inspect(mod)}) names unknown permission #{inspect(perm)}"
    end

    :ok
  end

  defp validate_permission!(mod, key, other, _names) do
    raise ArgumentError,
          "storage uploader #{inspect(key)} (#{inspect(mod)}) has invalid permission #{inspect(other)}"
  end
end
