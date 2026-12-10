defmodule GoodBase.PgRest.TestPermissions do
  @moduledoc false

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  def key, do: "pgrest_test"

  @impl true
  def name, do: "PgRest Test"

  @impl true
  def permissions do
    [
      %Permission{
        name: "pgrest_test:view",
        description: "View test resources",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "pgrest_test:create",
        description: "Create test resources",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "pgrest_test:manage",
        description: "Manage test resources",
        default_roles: [:admin]
      }
    ]
  end
end
