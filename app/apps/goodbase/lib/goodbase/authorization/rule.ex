defmodule GoodBase.Authorization.Rule do
  @moduledoc """
  What one entry point needs: a credential scope and a permission.

  MCP tools (`GoodBase.MCP.Tools`) and JSON API actions
  (`GoodBaseWeb.ApiAccess`) both declare one with `access`:

      access "list_invoices", scope: :read, permission: "invoices:view"
      access :index, scope: :read, permission: "invoices:view"

  A request passes when its credential was granted the scope and the member
  holds the permission. The two are checked separately: the scope limits the
  credential (an OAuth token, an API key), the permission comes from the
  member's roles, resolved on every request.

  The scope is named per channel: `:read` is `mcp:read` for an MCP token and
  `api:read` for an API key. Write does not imply read. `permission: nil`
  lets any member who may use the channel through.

  A service account passes only a rule that accepts service accounts. A rule
  with a permission does unless it says `service_account: false`. A rule with
  `permission: nil` does not unless it says `service_account: true`, because
  nothing else would limit a service account there.
  """

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization.{Catalog, Policy}

  @enforce_keys [:scope, :permission]
  defstruct [
    :scope,
    :permission,
    :registration,
    :service_account,
    superadmin: false,
    superadmin_login: false,
    cross_account: false,
    user_scoped: false
  ]

  @type kind :: :read | :write | String.t()
  @type t :: %__MODULE__{
          scope: String.t(),
          registration: GoodBase.Plugins.Registration.t() | nil,
          permission: String.t() | nil,
          superadmin: boolean(),
          superadmin_login: boolean(),
          cross_account: boolean(),
          user_scoped: boolean(),
          service_account: boolean() | nil
        }

  @kinds [:read, :write]
  @option_keys [
    :scope,
    :permission,
    :superadmin,
    :superadmin_login,
    :cross_account,
    :user_scoped,
    :service_account
  ]

  @doc "The scope kinds a rule may name."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The scope a rule of `kind` needs on `channel`: `scope_name("api", :read)`
  is `"api:read"`.
  """
  @spec scope_name(String.t(), kind()) :: String.t()
  def scope_name(channel, kind) when kind in @kinds, do: "#{channel}:#{kind}"

  def scope_name(_channel, name) when is_binary(name), do: name

  @doc "The rule for `kind` and `permission` on `channel`."
  @spec new(String.t(), kind(), String.t() | nil, keyword()) :: t()
  def new(channel, kind, permission, opts \\ []) do
    %__MODULE__{
      scope: scope_name(channel, kind),
      permission: permission,
      superadmin: Keyword.get(opts, :superadmin, false),
      superadmin_login: Keyword.get(opts, :superadmin_login, false),
      cross_account: Keyword.get(opts, :cross_account, false),
      user_scoped: Keyword.get(opts, :user_scoped, false),
      service_account: opts[:service_account]
    }
  end

  @doc """
  Validates the options of an `access` declaration at compile time and
  returns `{kind, permission}`. `label` names the declaration in errors, as
  in `access "list_things"`.

  `scope:` accepts `:read`, `:write` or a registered scope name. `permission:` must be a literal
  permission name or `nil`. The name is checked against the catalog later,
  when the rules are collected: the catalog includes the user app's
  features, which may not be compiled yet.
  """
  @spec validate!(String.t(), term()) :: {kind(), String.t() | nil}
  def validate!(label, opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError,
            "#{label}: expects options, as in scope: :read, permission: \"things:view\""
    end

    {fetch_scope!(label, opts), fetch_permission!(label, opts)}
  end

  @doc """
  Validates the options of an `access` declaration that also allows
  `superadmin: true` for installation-wide operations, `user_scoped: true` for
  authenticated user operations without an account header, and `cross_account: true`
  for account actions that accept cross-account admin API keys, and
  `service_account:` to accept or refuse service accounts. Returns
  `{kind, permission, options}`, where the options hold `superadmin:` and
  whichever others the declaration sets.

  When `superadmin: true` or `user_scoped: true`, `permission:` must be omitted
  or `nil`, and they cannot be combined with each other or with `cross_account: true`.
  `superadmin: true` also rejects `service_account: true`.

  `superadmin_login: true` stands alone with `scope:`. It admits only a
  superadmin's own OAuth login, which names an account it need not belong to.
  The login gets no permission in that account, so the action must decide what
  it may read.
  Unknown options raise.
  """
  @spec validate_options!(String.t(), term()) :: {kind(), String.t() | nil, keyword()}
  def validate_options!(label, opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError,
            "#{label}: expects options, as in scope: :read, permission: \"things:view\""
    end

    reject_unknown_options!(label, opts)
    scope = fetch_scope!(label, opts)

    if fetch_boolean!(label, opts, :superadmin_login, false),
      do: superadmin_login!(label, scope, opts),
      else: declared_options!(label, scope, opts)
  end

  defp superadmin_login!(label, scope, opts) do
    if Keyword.keys(opts) -- [:scope, :superadmin_login] != [] do
      raise ArgumentError, "#{label}: superadmin_login: true can only be combined with scope:"
    end

    {scope, nil, [superadmin_login: true]}
  end

  defp declared_options!(label, scope, opts) do
    cross_account = fetch_boolean!(label, opts, :cross_account, false)
    user_scoped = fetch_boolean!(label, opts, :user_scoped, false)
    superadmin = fetch_boolean!(label, opts, :superadmin, false)
    service_account = fetch_boolean!(label, opts, :service_account, nil)

    if superadmin and service_account do
      raise ArgumentError,
            "#{label}: superadmin: true cannot be combined with service_account: true"
    end

    {scope, permission, rule_opts} =
      account_options!(label, opts, scope, {superadmin, user_scoped, cross_account})

    if is_nil(service_account),
      do: {scope, permission, rule_opts},
      else: {scope, permission, rule_opts ++ [service_account: service_account]}
  end

  defp account_options!(label, opts, scope, {superadmin, user_scoped, cross_account}) do
    cond do
      superadmin and user_scoped ->
        raise ArgumentError,
              "#{label}: superadmin: true cannot be combined with user_scoped: true"

      superadmin ->
        validate_superadmin!(label, scope, opts, cross_account)

      user_scoped ->
        validate_user_scoped!(label, scope, opts, cross_account)

      true ->
        {scope, fetch_permission!(label, opts), account_rule_opts(cross_account)}
    end
  end

  defp validate_superadmin!(label, scope, opts, cross_account) do
    if cross_account do
      raise ArgumentError,
            "#{label}: superadmin: true cannot be combined with cross_account: true"
    end

    case Keyword.get(opts, :permission) do
      nil ->
        {scope, nil, [superadmin: true]}

      other ->
        raise ArgumentError,
              "#{label}: superadmin: true cannot be combined with permission: #{inspect(other)}"
    end
  end

  defp validate_user_scoped!(label, scope, opts, cross_account) do
    if cross_account do
      raise ArgumentError,
            "#{label}: user_scoped: true cannot be combined with cross_account: true"
    end

    case Keyword.get(opts, :permission) do
      nil ->
        {scope, nil, [superadmin: false, user_scoped: true]}

      other ->
        raise ArgumentError,
              "#{label}: user_scoped: true cannot be combined with permission: #{inspect(other)}"
    end
  end

  defp account_rule_opts(true), do: [superadmin: false, cross_account: true]
  defp account_rule_opts(false), do: [superadmin: false]

  defp fetch_boolean!(label, opts, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} when is_boolean(value) ->
        value

      {:ok, other} ->
        raise ArgumentError,
              "#{label}: #{key}: must be a boolean, got: #{Macro.to_string(other)}"

      :error ->
        default
    end
  end

  defp reject_unknown_options!(label, opts) do
    case Keyword.keys(opts) -- @option_keys do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "#{label}: unknown option(s) #{inspect(Enum.uniq(unknown))}; " <>
                "expected :scope with :permission, superadmin: true, superadmin_login: true, or user_scoped: true"
    end
  end

  defp fetch_scope!(label, opts) do
    case Keyword.fetch(opts, :scope) do
      {:ok, scope} when scope in @kinds or (is_binary(scope) and byte_size(scope) > 0) ->
        scope

      {:ok, other} ->
        raise ArgumentError,
              "#{label}: scope: must be :read or :write or a registered name, got: #{Macro.to_string(other)}"

      :error ->
        raise ArgumentError, "#{label}: scope: is required (:read or :write)"
    end
  end

  defp fetch_permission!(label, opts) do
    case Keyword.fetch(opts, :permission) do
      {:ok, permission} when is_binary(permission) or is_nil(permission) ->
        permission

      {:ok, other} ->
        raise ArgumentError,
              "#{label}: permission: must be a literal permission name or nil, " <>
                "got: #{Macro.to_string(other)}"

      :error ->
        raise ArgumentError,
              "#{label}: permission: is required (or pass superadmin: true); " <>
                "write permission: nil to allow any member who may use the channel"
    end
  end

  @doc "Whether the rule names a permission outside the current catalog."
  @spec unknown_permission?(t()) :: boolean()
  def unknown_permission?(%__MODULE__{permission: nil}), do: false

  def unknown_permission?(%__MODULE__{permission: permission}),
    do: not MapSet.member?(Catalog.names(), permission)

  @doc "Whether `granted`, a credential's scopes, includes the rule's scope."
  @spec scope_granted?(t(), [String.t()]) :: boolean()
  def scope_granted?(%__MODULE__{scope: scope}, granted), do: scope in granted

  @doc """
  Whether the scope holds the rule's permission. When `superadmin: true`,
  the user must be a non-impersonating superadmin regardless of account role.
  For an admin API key on an account action (`superadmin: false`), both the
  rule and the key must opt in to `cross_account: true` and an account must be
  selected (bypassing any per-account permission allowlist). Otherwise,
  `permission: nil` needs none and any other rule requires the permission to be
  in `scope.permissions` (which `GoodBase.Authorization.resolve/2` already
  populates with the account's allowed catalog permissions for owners).

  A service account credential needs a rule that accepts service accounts, and
  then the permission, if the rule names one. A rule of a plugin registration
  without a permission is never open to one.
  """
  @spec permitted?(t(), Scope.t()) :: boolean()
  def permitted?(%__MODULE__{registration: %{} = row, permission: permission} = rule, scope) do
    admitted?(rule, scope) and
      match?({:ok, _}, GoodBase.Plugins.Access.authorize(scope, row, permission))
  end

  def permitted?(rule, scope) do
    admitted?(rule, scope) and granted?(rule, scope) and
      (is_nil(rule.permission) or
         Policy.check(scope, rule.permission, nil) == :ok)
  end

  defp admitted?(rule, scope) do
    cond do
      Scope.external_service?(scope) -> accepts_service_account?(rule)
      service_identity?(scope) -> false
      true -> not Scope.internal?(scope)
    end
  end

  # A service account mixed with a person or an execution is nobody.
  defp service_identity?(%Scope{service_account: nil, service_credential: nil}), do: false
  defp service_identity?(%Scope{}), do: true
  defp service_identity?(_), do: false

  @doc """
  Whether the rule lets service account credentials through: as declared with
  `service_account:`, or else only when the rule names a permission.
  """
  @spec accepts_service_account?(t()) :: boolean()
  def accepts_service_account?(%__MODULE__{superadmin: true}), do: false

  def accepts_service_account?(%__MODULE__{service_account: nil, permission: permission}),
    do: is_binary(permission)

  def accepts_service_account?(%__MODULE__{service_account: accepts}), do: accepts

  defp granted?(%__MODULE__{superadmin: true}, %{impersonator: %{}}), do: false
  defp granted?(%__MODULE__{superadmin: true}, %{user: %{superadmin: true}}), do: true
  defp granted?(%__MODULE__{superadmin: true}, _scope), do: false

  defp granted?(%__MODULE__{superadmin_login: true}, scope),
    do: Scope.superadmin?(scope) and is_nil(scope.admin_api_key)

  defp granted?(
         %__MODULE__{cross_account: true},
         %{
           admin_api_key: %{cross_account: true},
           user: %{superadmin: true},
           account: %{id: _},
           impersonator: nil
         }
       ),
       do: true

  defp granted?(_rule, %{admin_api_key: %{}}), do: false
  defp granted?(%__MODULE__{permission: nil}, _scope), do: true

  defp granted?(%__MODULE__{permission: permission}, %{permissions: permissions}),
    do: MapSet.member?(permissions, permission)
end
