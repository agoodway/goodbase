defmodule GoodBase.Webhooks.Permissions do
  @moduledoc """
  Permissions for webhooks. List this module under
  `config :goodbase, GoodBase.Authorization, features: [...]` to turn them on.

  Both default to Admin only: delivery payloads can carry any data the
  product emits.
  """

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc "Returns `\"webhooks\"`."
  @spec key() :: String.t()
  def key, do: "webhooks"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Webhooks"

  @impl true
  @doc "Returns the webhook permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "webhooks:view",
        description: "See this account's webhook endpoints and deliveries",
        default_roles: [:admin]
      },
      %Permission{
        name: "webhooks:manage",
        description: "Create, change and delete endpoints, see their secrets, and redeliver",
        default_roles: [:admin]
      }
    ]
  end
end
