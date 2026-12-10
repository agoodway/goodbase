defmodule GoodBase.Authorization.Features.Account do
  @moduledoc "Permissions for managing an account's settings."

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\"account\"`."
  @spec key() :: String.t()
  def key, do: "account"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Account"

  @impl true
  @doc "Returns the account settings permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "account:manage",
        description: "Edit the account's settings, such as its time zone",
        default_roles: [:admin]
      }
    ]
  end
end
