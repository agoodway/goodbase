defmodule GoodBase.MCP do
  @moduledoc """
  The MCP boundary: who may connect to an account over MCP, and the MCP
  settings.

  Configured with `config :goodbase, GoodBase.MCP, enabled: boolean, server: module`.
  """

  alias GoodBase.AccountProfiles.MCPOperations
  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.{Authorization, DomainExtensions, Extensions, Plugins}
  alias GoodBase.Authorization.Rule
  alias GoodBase.MCP.{PluginTool, Policy}
  alias GoodBase.Plugins.{Access, Activation, Registration}

  @doc """
  The account scope for a user connecting over MCP: loaded, and holding
  `mcp:connect`. A non-member, or a member without the permission, is
  unauthorized.
  """
  @spec connect_scope(User.t(), Account.t()) :: {:ok, Scope.t()} | {:error, :unauthorized}
  def connect_scope(%User{} = user, %Account{} = account) do
    with {:ok, scope} <- Authorization.load_scope(Scope.for_user(user), account),
         true <- Authorization.can?(scope, "mcp:connect") do
      {:ok, Scope.apply_loaders(scope, :mcp)}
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
      %User{superadmin: true} = fresh -> {:ok, Scope.apply_loaders(Scope.for_user(fresh), :mcp)}
      _ -> {:error, :unauthorized}
    end
  end

  def connect_admin_scope(_user), do: {:error, :unauthorized}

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
    if enabled?(), do: account_tools(scope), else: []
  end

  defp account_tools(scope) do
    rules = Policy.rules()
    visible = PluginTool.visible(rules, scope)
    hidden = MCPOperations.disabled(rules, scope)

    descriptions =
      [server() | components()]
      |> Enum.flat_map(& &1.__mcp_dsl_component__().tools)
      |> Map.new(&{&1.id, description(&1)})

    rules
    |> Enum.filter(fn {name, rule} ->
      name not in hidden and Map.has_key?(descriptions, name) and
        (not PluginTool.plugin?(rule) or Map.has_key?(visible, name)) and
        (is_nil(rule.registration) or permitted?(name, rule, scope))
    end)
    |> Enum.map(fn {name, %Rule{} = rule} ->
      %{
        name: name,
        description: descriptions[name],
        scope: rule.scope,
        permission: rule.permission,
        allowed?:
          not is_nil(rule.registration) or PluginTool.plugin?(rule) or
            Rule.permitted?(rule, scope)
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
  Whether the account's MCP endpoint is in use: MCP is enabled, and the
  account's allowed permissions include `mcp:connect`. An account without that
  permission has MCP switched off for everyone.
  """
  @spec enabled_for?(Scope.t() | Account.t() | Ecto.UUID.t()) :: boolean()
  def enabled_for?(account) do
    enabled?() and MapSet.member?(Authorization.allowed_permissions(account), "mcp:connect")
  end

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
  def admin_server do
    case Keyword.fetch(config(), :admin_server) do
      {:ok, :composite} ->
        GoodBase.MCP.DefaultAdminServer

      {:ok, server} ->
        server

      :error ->
        if admin_components() != [] or skills_dirs(:admin) != [],
          do: GoodBase.MCP.DefaultAdminServer
    end
  end

  @doc "Extra components exposed through the admin server."
  @spec admin_components() :: [module()]
  def admin_components,
    do:
      GoodBase.Extensions.entries(:extra_admin_mcp_components) ++
        Keyword.get(config(), :admin_components, []) ++
        if(enabled?(), do: native_components(:admin), else: [])

  @doc "Providers of optional MCP declarations for one endpoint."
  @spec extensions(Policy.audience()) :: [module()]
  def extensions(:account), do: GoodBase.Extensions.entries(:extra_mcp_extensions)
  def extensions(:admin), do: GoodBase.Extensions.entries(:extra_admin_mcp_extensions)

  @doc "Returns request middleware in outer-to-inner order."
  @spec middleware() :: [module()]
  def middleware,
    do:
      GoodBase.Extensions.entries(:extra_mcp_middleware) ++ Keyword.get(config(), :middleware, [])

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
    modules = Enum.uniq(extra ++ configured)

    if enabled?(),
      do: Enum.uniq(modules ++ native_components(:account)),
      else: Enum.reject(modules, &plugin_component?/1)
  end

  @doc "Requires exact host grants for installation tools without a static permission."
  @spec validate_component!(Registration.t()) :: :ok
  def validate_component!(%{options: %{module: module}} = row) do
    unless function_exported?(module, :__mcp_dsl_component__, 0) and
             function_exported?(module, :__mcp_access__, 0) and
             valid_component?(module.__mcp_access__(), Registration.policy!(row)) do
      raise ArgumentError,
            "invalid #{row.plugin_id}.mcp_component #{row.key}: account permission or explicit host policy required"
    end

    :ok
  end

  defp valid_component?([], _), do: false

  defp valid_component?(rules, nil) do
    Enum.all?(rules, fn {_, _, permission, admin} -> is_binary(permission) and not admin end)
  end

  defp valid_component?(rules, actions) do
    expected =
      Map.new(rules, fn
        {name, :read, nil, false} -> {name, {:member, :read}}
        {name, scope, nil, true} -> {name, {:superadmin, scope}}
        {name, _, _, _} -> {name, nil}
      end)

    expected == actions and not Enum.member?(Map.values(expected), nil) and
      length(Enum.uniq_by(rules, &elem(&1, 3))) == 1
  end

  @doc "Selects the endpoint from the validated access declarations."
  @spec audience(Registration.t()) :: Policy.audience()
  def audience(row) do
    if match?([{_, _, _, true} | _], row.options.module.__mcp_access__()),
      do: :admin,
      else: :account
  end

  @doc "Validates each affected server with its own components."
  @spec validate_components!([Registration.t()]) :: :ok
  def validate_components!(rows) do
    Extensions.unique!(Enum.map(rows, & &1.options.module), :mcp_component)

    audiences =
      for row <- rows, enabled?(), DomainExtensions.enabled?(row), uniq: true, do: audience(row)

    Enum.each(audiences, &validate_server!/1)
  end

  defp validate_server!(audience) do
    {server, modules} =
      case audience do
        :admin -> {admin_server(), admin_components()}
        :account -> {server(), components()}
      end

    case Policy.build(server, audience, modules) do
      {:ok, _} -> :ok
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  defp native_components(audience) do
    for row <- Registration.list(Plugins.current(), :mcp_component),
        audience(row) == audience,
        DomainExtensions.enabled?(row),
        do: row.options.module
  end

  @doc "Applies the same native grant to discovery and execution."
  @spec permitted?(String.t(), Rule.t(), Scope.t()) :: boolean()
  def permitted?(name, %Rule{registration: %{policy_actions: actions}} = rule, scope)
      when is_map(actions),
      do: match?({:ok, _}, pin_policy(name, rule, scope))

  def permitted?(_, rule, scope), do: Rule.permitted?(rule, scope)

  @doc "Pins an installation grant to its exact tool, principal and generation."
  @spec pin_policy(String.t(), Rule.t(), Scope.t()) :: {:ok, term()} | {:error, :unavailable}
  def pin_policy(name, %{registration: row} = rule, scope) do
    with %{activation: :installation, registrations: rows} <-
           Plugins.catalog().by_id[row.plugin_id],
         true <- row in rows and DomainExtensions.enabled?(row),
         {:ok, pin} <- authorize_policy(row.policy_actions[name], rule, scope) do
      {:ok, {:policy, name, pin}}
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp authorize_policy(
         {:member, :read},
         %{scope: "mcp:read", superadmin: false, registration: row},
         %Scope{impersonator: nil, service_account: nil} = scope
       ) do
    Access.authorize(scope, row, "mcp:connect")
  end

  defp authorize_policy(
         {:superadmin, action},
         %{superadmin: true, registration: row, scope: required},
         %Scope{account: nil, admin_api_key: nil} = scope
       ) do
    with true <- required == "mcp:#{action}" and Scope.superadmin?(scope),
         %User{superadmin: true} <- Accounts.get_user(scope.user.id) do
      Activation.resolve(:installation, row.plugin_id, row.capability)
    end
  end

  defp authorize_policy(_, _, _), do: {:error, :unavailable}

  defp plugin_component?(module) do
    is_atom(module) and Code.ensure_loaded?(module) and
      function_exported?(module, :__mcp_plugin_tools__, 0) and
      map_size(module.__mcp_plugin_tools__()) > 0
  end

  @doc """
  The directory of Agent Skills the MCP endpoint serves, or `nil` (the
  default) for none. Set by `config :goodbase, GoodBase.MCP, skills:` to a
  path, or to `{app, path}` for a path inside that app's directory, such as
  `{:my_app, "priv/skills"}`, which also works in a release.
  """
  @spec skills_dir() :: Path.t() | nil
  def skills_dir, do: List.first(skills_dirs(:account))

  @doc "Resolves skill directories for a single server audience."
  @spec skills_dirs(:admin | :account) :: [Path.t()]
  def skills_dirs(audience) do
    {extra, key} =
      if audience == :account,
        do: {:extra_mcp_skills, :skills},
        else: {:extra_admin_mcp_skills, :admin_skills}

    Enum.map(GoodBase.Extensions.entries(extra) ++ List.wrap(config()[key]), fn
      {app, path} -> Application.app_dir(app, path)
      path when is_binary(path) -> path
      _ -> raise ArgumentError, "invalid MCP skill directory"
    end)
  end

  defp config, do: Application.get_env(:goodbase, __MODULE__, [])
end
