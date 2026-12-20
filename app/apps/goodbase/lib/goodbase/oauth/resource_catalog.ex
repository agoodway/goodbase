defmodule GoodBase.Oauth.ResourceDef do
  @moduledoc "An additional protected resource under the issuer origin."
  @enforce_keys [:key, :path, :scopes]
  defstruct [:key, :path, :scopes, skip_consent?: false]
end

defmodule GoodBase.Oauth.ResourceCatalog do
  @moduledoc "Resolves additional protected resources by exact issuer-relative path."
  alias GoodBase.Extensions
  alias GoodBase.Oauth

  @doc "Configured resources in registration order."
  @spec list() :: [map()]
  def list,
    do:
      Extensions.entries(:extra_oauth_resources) ++
        Keyword.get(Application.get_env(:goodbase, Oauth, []), :resources, [])

  @doc "Finds a custom resource by key."
  @spec get(atom()) :: map() | nil
  def get(key), do: Enum.find(list(), &(&1.key == key))

  @doc "Finds a custom resource by canonical URL."
  @spec find(String.t()) :: map() | nil
  def find(url), do: Enum.find(list(), &(Oauth.issuer() <> &1.path == url))

  @doc "Validates resource keys, paths and scope references."
  @spec validate!() :: :ok
  def validate! do
    for resource <- list() do
      unless valid?(resource), do: raise(ArgumentError, "invalid OAuth resource definition")
    end

    Extensions.unique!(Enum.map(list(), & &1.key), :oauth_resource)
    Extensions.unique!(Enum.map(list(), & &1.path), :oauth_resource_path)
  end

  defp valid?(%{key: key, path: path, scopes: [_ | _] = scopes} = resource) do
    is_atom(key) and key not in [nil, false, true, :api, :admin, :account] and
      is_binary(path) and Regex.match?(~r|\A/[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*\z|, path) and
      path not in ["/api/v1", "/admin/mcp"] and not String.starts_with?(path, "/accounts/") and
      is_boolean(Map.get(resource, :skip_consent?, false)) and
      Enum.all?(scopes, &(&1 in Oauth.api_scopes()))
  end

  defp valid?(_), do: false
end
