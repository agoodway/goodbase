defmodule GoodBase.Authorization.Features.ApiKeys do
  @moduledoc "Permissions for calling the JSON API with API keys."

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\"api_keys\"`."
  @spec key() :: String.t()
  def key, do: "api_keys"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "API keys"

  @impl true
  @doc "Returns the API key permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "api_keys:use",
        description: "Create your own API keys and call the API with them",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "api_keys:manage",
        description: "See and revoke every member's API keys",
        default_roles: [:admin]
      }
    ]
  end
end
