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
  """

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization.Catalog

  @enforce_keys [:scope, :permission]
  defstruct [:scope, :permission, superadmin: false]

  @type kind :: :read | :write
  @type t :: %__MODULE__{
          scope: String.t(),
          permission: String.t() | nil,
          superadmin: boolean()
        }

  @kinds [:read, :write]
  @option_keys [:scope, :permission, :superadmin]

  @doc "The scope kinds a rule may name."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The scope a rule of `kind` needs on `channel`: `scope_name("api", :read)`
  is `"api:read"`.
  """
  @spec scope_name(String.t(), kind()) :: String.t()
  def scope_name(channel, kind) when kind in @kinds, do: "#{channel}:#{kind}"

  @doc "The rule for `kind` and `permission` on `channel`."
  @spec new(String.t(), kind(), String.t() | nil, keyword()) :: t()
  def new(channel, kind, permission, opts \\ []) do
    %__MODULE__{
      scope: scope_name(channel, kind),
      permission: permission,
      superadmin: Keyword.get(opts, :superadmin, false)
    }
  end

  @doc """
  Validates the options of an `access` declaration at compile time and
  returns `{kind, permission}`. `label` names the declaration in errors, as
  in `access "list_things"`.

  `scope:` must be `:read` or `:write`. `permission:` must be a literal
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
  `superadmin: true` for installation-wide operations. Returns
  `{kind, permission, [superadmin: boolean()]}`.

  When `superadmin: true`, `permission:` must be omitted or `nil`. Unknown
  options raise.
  """
  @spec validate_options!(String.t(), term()) :: {kind(), String.t() | nil, keyword()}
  def validate_options!(label, opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError,
            "#{label}: expects options, as in scope: :read, permission: \"things:view\""
    end

    reject_unknown_options!(label, opts)
    scope = fetch_scope!(label, opts)

    case Keyword.fetch(opts, :superadmin) do
      {:ok, true} ->
        case Keyword.get(opts, :permission) do
          nil ->
            {scope, nil, [superadmin: true]}

          other ->
            raise ArgumentError,
                  "#{label}: superadmin: true cannot be combined with permission: #{inspect(other)}"
        end

      {:ok, false} ->
        {scope, fetch_permission!(label, opts), [superadmin: false]}

      {:ok, other} ->
        raise ArgumentError,
              "#{label}: superadmin: must be a boolean, got: #{Macro.to_string(other)}"

      :error ->
        {scope, fetch_permission!(label, opts), [superadmin: false]}
    end
  end

  defp reject_unknown_options!(label, opts) do
    case Keyword.keys(opts) -- @option_keys do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "#{label}: unknown option(s) #{inspect(Enum.uniq(unknown))}; " <>
                "expected :scope with :permission or superadmin: true"
    end
  end

  defp fetch_scope!(label, opts) do
    case Keyword.fetch(opts, :scope) do
      {:ok, scope} when scope in @kinds ->
        scope

      {:ok, other} ->
        raise ArgumentError,
              "#{label}: scope: must be :read or :write, got: #{Macro.to_string(other)}"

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
  Otherwise, holding Owner holds every permission, and `permission: nil`
  needs none.
  """
  @spec permitted?(t(), Scope.t()) :: boolean()
  def permitted?(%__MODULE__{superadmin: true}, %{impersonator: %{}}), do: false
  def permitted?(%__MODULE__{superadmin: true}, %{user: %{superadmin: true}}), do: true
  def permitted?(%__MODULE__{superadmin: true}, _scope), do: false
  def permitted?(%__MODULE__{permission: nil}, _scope), do: true
  def permitted?(_rule, %{owner?: true}), do: true

  def permitted?(%__MODULE__{permission: permission}, %{permissions: permissions}),
    do: MapSet.member?(permissions, permission)
end
