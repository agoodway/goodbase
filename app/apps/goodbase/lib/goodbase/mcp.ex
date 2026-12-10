defmodule GoodBase.MCP do
  @moduledoc """
  The MCP boundary: who may connect to an account over MCP, and the MCP
  settings.

  Configured with `config :goodbase, GoodBase.MCP, enabled: boolean, server: module`.
  """

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, ApiKey, Scope, User}
  alias GoodBase.Authorization
  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.Policy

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

  @doc """
  The account scope for an API key used on `account`'s MCP endpoint.

  `api_key` comes from `GoodBase.Accounts.verify_api_token/1`, with its
  membership's user and account loaded. The key must belong to `account`, the
  user be confirmed, the account active, and the member hold both
  `api_keys:use` (to use keys at all) and `mcp:connect`. Anything else is
  unauthorized. Which tools the key may call is then decided by its `mcp:*`
  scopes and the member's permissions, as for an OAuth token.
  """
  @spec api_key_scope(ApiKey.t(), Account.t()) :: {:ok, Scope.t()} | {:error, :unauthorized}
  def api_key_scope(
        %ApiKey{account_user: %{user: %User{} = user, account: %Account{id: id}}},
        %Account{id: id} = account
      )
      when not is_nil(user.confirmed_at) do
    with {:ok, scope} <- connect_scope(user, account),
         true <- Authorization.can?(scope, "api_keys:use") do
      {:ok, scope}
    else
      _ -> {:error, :unauthorized}
    end
  end

  def api_key_scope(_api_key, _account), do: {:error, :unauthorized}

  @typedoc "One tool of the running server, as `tools/1` lists it."
  @type tool :: %{
          name: String.t(),
          description: String.t() | nil,
          scope: String.t(),
          permission: String.t() | nil,
          allowed?: boolean()
        }

  @doc """
  The running server's tools, by name, with the OAuth scope and permission
  each needs and whether `scope`'s member holds that permission. MCP Apps
  views (`ui://` resources) are left out.
  """
  @spec tools(Scope.t()) :: [tool()]
  def tools(%Scope{} = scope) do
    rules = Policy.rules()

    descriptions =
      [server() | components()]
      |> Enum.flat_map(& &1.__mcp_dsl_component__().tools)
      |> Map.new(&{&1.id, description(&1)})

    rules
    |> Enum.reject(fn {name, _rule} -> Policy.ui_resource?(name) end)
    |> Enum.map(fn {name, %Rule{} = rule} ->
      %{
        name: name,
        description: descriptions[name],
        scope: rule.scope,
        permission: rule.permission,
        allowed?: Rule.permitted?(rule, scope)
      }
    end)
    |> Enum.sort_by(& &1.name)
  end

  defp description(%{definition: %{description: description}}) when is_binary(description),
    do: description

  defp description(_tool), do: nil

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

  @doc """
  Extra `GoodBase.MCP.Tools` component modules mounted alongside `server/0`:
  optional-app components from `config :goodbase, :extra_mcp_components`
  (keyword map of `key: Module` or `key: [Module, ...]`, skipping `false` and
  `nil`), followed by user-app components from
  `config :goodbase, GoodBase.MCP, components: [...]`.
  """
  @spec components() :: [module()]
  def components do
    extra =
      :goodbase
      |> Application.get_env(:extra_mcp_components, [])
      |> Keyword.values()
      |> List.flatten()
      |> Enum.reject(&(&1 in [nil, false]))

    configured = Keyword.get(config(), :components, [])
    Enum.uniq(extra ++ configured)
  end

  @doc """
  The directory of Agent Skills the MCP endpoint serves, or `nil` (the
  default) for none. Set by `config :goodbase, GoodBase.MCP, skills:` to a
  path, or to `{app, path}` for a path inside that app's directory, such as
  `{:my_app, "priv/skills"}`, which also works in a release.
  """
  @spec skills_dir() :: Path.t() | nil
  def skills_dir do
    case Keyword.get(config(), :skills) do
      {app, path} when is_atom(app) and is_binary(path) -> Application.app_dir(app, path)
      path when is_binary(path) or is_nil(path) -> path
    end
  end

  defp config, do: Application.get_env(:goodbase, __MODULE__, [])
end
