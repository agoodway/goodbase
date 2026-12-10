defmodule GoodBase.MCP do
  @moduledoc """
  The MCP boundary: who may connect to an account over MCP, and the MCP
  settings.

  Configured with `config :goodbase, GoodBase.MCP, enabled: boolean, server: module`.
  """

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.Authorization

  @doc """
  The account scope for a user connecting over MCP: loaded, and holding
  `mcp:connect`. A non-member, or a member without the permission, is
  unauthorized.
  """
  @spec connect_scope(User.t(), Account.t()) :: {:ok, Scope.t()} | {:error, :unauthorized}
  def connect_scope(%User{} = user, %Account{} = account) do
    with {:ok, scope} <- Authorization.load_scope(Scope.for_user(user), account),
         true <- Authorization.can?(scope, "mcp:connect") do
      {:ok, scope}
    else
      _ -> {:error, :unauthorized}
    end
  end

  @doc """
  The operator scope for a user connecting to `/admin/mcp`.

  Only superadmins may connect. Re-reads the user from the database so a stale
  in-memory struct cannot connect after superadmin revocation. The scope has no
  account (`account: nil`).
  """
  @spec connect_admin_scope(User.t()) :: {:ok, Scope.t()} | {:error, :unauthorized}
  def connect_admin_scope(%User{id: id, superadmin: true}) when is_binary(id) do
    case Accounts.get_user(id) do
      %User{superadmin: true} = fresh -> {:ok, Scope.for_user(fresh)}
      _ -> {:error, :unauthorized}
    end
  end

  def connect_admin_scope(_user), do: {:error, :unauthorized}

  @doc "Whether the MCP endpoint is enabled. Defaults to `true`."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true)

  @doc """
  Whether the admin MCP endpoint (`/admin/mcp`) is enabled: MCP is enabled
  and an `admin_server:` module is configured.
  """
  @spec admin_enabled?() :: boolean()
  def admin_enabled?, do: enabled?() and not is_nil(admin_server())

  @doc """
  The children `GoodBase.Application` starts for the MCP feature: the MCP
  supervisor, or none when `enabled?` is false. Defaults to `enabled?/0`.
  """
  @spec children(boolean()) :: [module()]
  def children(enabled? \\ enabled?())
  def children(true), do: [GoodBase.MCP.Supervisor]
  def children(false), do: []

  @doc "The account MCP server module. Defaults to `GoodBase.MCP.DefaultServer`."
  @spec server() :: module()
  def server, do: Keyword.get(config(), :server, GoodBase.MCP.DefaultServer)

  @doc """
  The admin MCP server module for `/admin/mcp`, or `nil` when admin MCP is
  not configured (the default).
  """
  @spec admin_server() :: module() | nil
  def admin_server, do: Keyword.get(config(), :admin_server)

  defp config, do: Application.get_env(:goodbase, __MODULE__, [])
end
