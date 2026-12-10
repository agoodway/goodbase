defmodule GoodBase.Authorization.Features.Files do
  @moduledoc "Permissions for managed file storage (`GoodBase.Storage`)."

  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  @doc ~S|Returns `"files"`.|
  @spec key() :: String.t()
  def key, do: "files"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Files"

  @impl true
  @doc "Returns the file storage permissions."
  @spec permissions() :: [Permission.t()]
  def permissions do
    [
      %Permission{
        name: "files:view",
        description: "View and download files stored in the account",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "files:upload",
        description: "Upload new files to the account",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "files:delete",
        description: "Delete files the member uploaded",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "files:manage",
        description: "Delete any member's files in the account",
        default_roles: [:admin]
      }
    ]
  end
end
