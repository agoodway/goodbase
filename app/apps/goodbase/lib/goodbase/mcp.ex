defmodule GoodBase.MCP do
  @moduledoc """
  The MCP boundary: who may connect to an account over MCP, and the MCP
  settings.

  Configured with `config :goodbase, GoodBase.MCP, enabled: boolean, server: module`.
  """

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

  @doc "Whether the MCP endpoint is enabled. Defaults to `true`."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true)

  @doc """
  The children `GoodBase.Application` starts for the MCP feature: the MCP
  supervisor and the OAuth client-metadata cache, or none when `enabled?` is
  false. Defaults to `enabled?/0`.
  """
  @spec children(boolean()) :: [module()]
  def children(enabled? \\ enabled?())
  def children(true), do: [GoodBase.MCP.Supervisor, GoodBase.Oauth.MetadataCache]
  def children(false), do: []

  @doc "The MCP server module. Defaults to `GoodBase.MCP.DefaultServer`."
  @spec server() :: module()
  def server, do: Keyword.get(config(), :server, GoodBase.MCP.DefaultServer)

  defp config, do: Application.get_env(:goodbase, __MODULE__, [])
end
