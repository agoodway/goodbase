defmodule GoodBase.Search.PaidPermissions do
  @moduledoc "Account permissions for paid search."
  @behaviour GoodBase.Authorization.Feature
  alias GoodBase.Authorization.Permission
  @impl true
  def key, do: "search"
  @impl true
  def name, do: "Search"
  @impl true
  def permissions do
    [
      %Permission{
        name: "search:query",
        description: "Run paid search queries",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "search:paid_embed",
        description: "Generate paid embeddings in the background",
        default_roles: []
      }
    ]
  end
end
