defmodule GoodBase.PgRest.Resource do
  @moduledoc """
  Thin Goodbase wrapper over `PgRest.Resource` with per-operation permissions
  and account scoping.

      defmodule MyApp.API.Task do
        use Ecto.Schema
        use GoodBase.PgRest.Resource,
          permissions: [
            read: "tasks:view",
            create: "tasks:create",
            update: "tasks:manage",
            delete: "tasks:manage"
          ]

        schema "tasks" do
          field :title, :string
          belongs_to :account, GoodBase.Accounts.Account
          timestamps(type: :utc_datetime)
        end
      end

  ## Options

    * `:permissions` (required) - keyword list mapping operations (`:read`,
      `:create`, `:update`, `:delete`, and optional `:explain`) to a permission
      name from `GoodBase.Authorization.Catalog` or `nil` (any member who may
      use API keys).
    * `:allow` - defaults to the resource operations declared in `:permissions`.
      When given explicitly, every allowed operation must have a `:permissions`
      entry and no extra resource operation may appear in `:permissions`.
    * `:account_scoped` - boolean (default `true`). When `true`:
      * wraps `scope/2` (composing with any custom `scope/2`) to filter rows by
        `account_field == context.account.id`, failing closed if `context.account`
        is missing;
      * wraps `changeset/3` (composing with any custom `changeset/3`) to force
        `account_field` to `context.account.id` on `:create`/`:upsert` and drop
        changes to `account_field` on `:update`;
      * removes `account_field` from client-writable fields so clients attempting
        to supply it receive `403` `42501`.
    * `:account_field` - schema field holding the account id (default `:account_id`).
    * Any remaining `PgRest.Resource` option (`:custom_params`, `:after_load`,
      `:unique_key`, `:readable`, `:writable`, `:relationships`) passes through.

  Custom `changeset/3` functions on an account-scoped resource must not list
  `:account_field` in `cast/4` or `validate_required/2`.

  Note (`pgrest` v0.8.0): `POST /<table>?columns=...` filters changeset output
  to the listed columns, which drops the injected `:account_field` because it
  is not client-writable. The insert fails closed (`23502` or `42501`); omit
  `columns=` (use uniform object keys on bulk inserts) for account-scoped
  resources.
  """

  import Ecto.Query, only: [where: 3]

  alias GoodBase.PgRest.Resource.PostCompile

  @resource_operations [:read, :create, :update, :delete]
  @permission_operations [:read, :create, :update, :delete, :explain]
  @goodbase_keys [:permissions, :account_scoped, :account_field]

  @doc "Injects Goodbase PgRest permissions, account scoping, and `PgRest.Resource`."
  defmacro __using__(opts) do
    opts = Macro.expand_literals(opts, __CALLER__)
    permissions = validate_permissions!(opts)
    allow = resolve_allow!(opts, permissions)
    account_scoped? = validate_account_scoped!(opts)
    account_field = validate_account_field!(opts)
    validate_writable_vs_account!(opts, account_scoped?, account_field)

    writable_opt = Keyword.get(opts, :writable, :all)

    pgrest_opts =
      opts
      |> Keyword.drop(@goodbase_keys)
      |> Keyword.put(:allow, allow)

    quote do
      @goodbase_pgrest_permissions unquote(Macro.escape(permissions))
      @goodbase_pgrest_account_scoped unquote(account_scoped?)
      @goodbase_pgrest_account_field unquote(account_field)
      @goodbase_pgrest_writable unquote(Macro.escape(writable_opt))

      @before_compile GoodBase.PgRest.Resource
      use PgRest.Resource, unquote(pgrest_opts)
      @before_compile PostCompile
      @after_compile GoodBase.PgRest.Resource
    end
  end

  @doc "Wraps `scope/2` and `changeset/3` and emits `__goodbase_pgrest__/0` before `PgRest.Resource` compiles."
  defmacro __before_compile__(env) do
    account_scoped? = Module.get_attribute(env.module, :goodbase_pgrest_account_scoped)
    account_field = Module.get_attribute(env.module, :goodbase_pgrest_account_field)
    permissions = Module.get_attribute(env.module, :goodbase_pgrest_permissions)

    scope_ast =
      if account_scoped?,
        do: build_scope_ast(Module.defines?(env.module, {:scope, 2}), account_field),
        else: nil

    changeset_ast =
      if account_scoped?,
        do: build_changeset_ast(Module.defines?(env.module, {:changeset, 3}), account_field),
        else: nil

    quote do
      @doc "Returns Goodbase PgRest permissions and account-scoping metadata."
      @spec __goodbase_pgrest__() :: %{
              permissions: %{optional(atom()) => String.t() | nil},
              account_scoped?: boolean(),
              account_field: atom()
            }
      def __goodbase_pgrest__ do
        %{
          permissions: unquote(Macro.escape(permissions)),
          account_scoped?: unquote(account_scoped?),
          account_field: unquote(account_field)
        }
      end

      unquote(scope_ast)
      unquote(changeset_ast)
    end
  end

  @doc "Verifies the configured `:account_field` exists in the Ecto schema after compilation."
  @spec __after_compile__(Macro.Env.t(), binary()) :: :ok
  def __after_compile__(env, _bytecode) do
    module = env.module

    if Module.get_attribute(module, :goodbase_pgrest_account_scoped) do
      field = Module.get_attribute(module, :goodbase_pgrest_account_field)
      fields = module.__schema__(:fields)

      unless field in fields do
        raise ArgumentError,
              "#{inspect(module)} sets account_scoped: true with account_field: #{inspect(field)}, " <>
                "which is not in schema fields #{inspect(fields)}"
      end
    end

    :ok
  end

  @doc """
  Applies the account scope predicate to `query` on `field`, failing closed with
  a `403 42501` `PgRest.Error` when `context` carries no account.
  """
  @spec apply_account_scope(Ecto.Query.t() | {:error, PgRest.Error.t()}, atom(), map()) ::
          Ecto.Query.t() | {:error, PgRest.Error.t()}
  def apply_account_scope({:error, _error} = error, _field, _context), do: error

  def apply_account_scope(query, field, %{account: %{id: account_id}})
      when not is_nil(account_id) do
    where(query, [r], field(r, ^field) == ^account_id)
  end

  def apply_account_scope(_query, _field, _context) do
    {:error,
     %PgRest.Error{
       status: 403,
       code: "42501",
       message: "Missing account context"
     }}
  end

  @doc """
  Enforces tenant ownership on a write changeset: forces `field` to
  `context.account.id` on `:create`/`:upsert`, strips changes to `field` on
  `:update`, and adds an error if `context` carries no account.
  """
  @spec apply_account_changeset(Ecto.Changeset.t(), atom(), map()) :: Ecto.Changeset.t()
  def apply_account_changeset(changeset, field, %{operation: :update, account: %{id: account_id}})
      when not is_nil(account_id) do
    Ecto.Changeset.delete_change(changeset, field)
  end

  def apply_account_changeset(changeset, field, %{account: %{id: account_id}})
      when not is_nil(account_id) do
    Ecto.Changeset.force_change(changeset, field, account_id)
  end

  def apply_account_changeset(changeset, field, _context) do
    changeset
    |> Ecto.Changeset.delete_change(field)
    |> Ecto.Changeset.add_error(field, "missing account context")
  end

  defp build_scope_ast(true, account_field) do
    quote do
      defoverridable scope: 2

      @doc "Applies the resource scope intersected with the caller's account."
      @impl PgRest.Resource
      def scope(query, context) do
        query
        |> super(context)
        |> GoodBase.PgRest.Resource.apply_account_scope(unquote(account_field), context)
      end
    end
  end

  defp build_scope_ast(false, account_field) do
    quote do
      @doc "Scopes queries to the caller's account."
      @impl PgRest.Resource
      def scope(query, context) do
        GoodBase.PgRest.Resource.apply_account_scope(query, unquote(account_field), context)
      end
    end
  end

  defp build_changeset_ast(true, account_field) do
    quote do
      defoverridable changeset: 3

      @doc "Applies the resource changeset while enforcing account ownership."
      @impl PgRest.Resource
      def changeset(struct, params, context) do
        struct
        |> super(params, context)
        |> GoodBase.PgRest.Resource.apply_account_changeset(unquote(account_field), context)
      end
    end
  end

  defp build_changeset_ast(false, account_field) do
    quote do
      @doc "Casts writable fields with `force_changes: true` and enforces account ownership."
      @impl PgRest.Resource
      def changeset(struct, params, context) do
        struct
        |> Ecto.Changeset.cast(params, __pgrest_effective__().writable_fields,
          force_changes: true
        )
        |> GoodBase.PgRest.Resource.apply_account_changeset(unquote(account_field), context)
      end
    end
  end

  defp validate_permissions!(opts) do
    case Keyword.fetch(opts, :permissions) do
      {:ok, perms} when is_list(perms) and perms != [] ->
        unless Keyword.keyword?(perms) do
          raise ArgumentError,
                "GoodBase.PgRest.Resource :permissions must be a keyword list, got: #{inspect(perms)}"
        end

        validate_permission_entries!(perms)
        Map.new(perms)

      {:ok, other} ->
        raise ArgumentError,
              "GoodBase.PgRest.Resource :permissions must be a non-empty keyword list, got: #{inspect(other)}"

      :error ->
        raise ArgumentError,
              "GoodBase.PgRest.Resource requires :permissions, e.g. permissions: [read: \"things:view\"]"
    end
  end

  defp validate_permission_entries!(perms) do
    keys = Keyword.keys(perms)

    case keys -- Enum.uniq(keys) do
      [] ->
        :ok

      [dup | _] ->
        raise ArgumentError,
              "GoodBase.PgRest.Resource :permissions declares #{inspect(dup)} more than once"
    end

    Enum.each(perms, fn {op, permission} ->
      unless op in @permission_operations do
        raise ArgumentError,
              "GoodBase.PgRest.Resource :permissions has unknown operation #{inspect(op)}; " <>
                "valid operations are #{inspect(@permission_operations)}"
      end

      unless is_binary(permission) or is_nil(permission) do
        raise ArgumentError,
              "GoodBase.PgRest.Resource :permissions for #{inspect(op)} must be a permission name string or nil, " <>
                "got: #{inspect(permission)}"
      end
    end)
  end

  defp resolve_allow!(opts, permissions) do
    perm_ops = Enum.filter(@resource_operations, &Map.has_key?(permissions, &1))

    case Keyword.fetch(opts, :allow) do
      :error ->
        if perm_ops == [] do
          raise ArgumentError,
                "GoodBase.PgRest.Resource :permissions must include at least one resource operation " <>
                  "from #{inspect(@resource_operations)}"
        end

        perm_ops

      {:ok, :all} ->
        ensure_allow_matches_permissions!(@resource_operations, perm_ops)
        :all

      {:ok, ops} when is_list(ops) ->
        ensure_allow_matches_permissions!(ops, perm_ops)
        ops

      {:ok, other} ->
        raise ArgumentError,
              "GoodBase.PgRest.Resource :allow must be :all or a list of operations, got: #{inspect(other)}"
    end
  end

  defp ensure_allow_matches_permissions!(allow_ops, perm_ops) do
    missing = allow_ops -- perm_ops
    extra = perm_ops -- allow_ops

    if missing != [] do
      raise ArgumentError,
            "GoodBase.PgRest.Resource :permissions is missing entries for allowed operations: #{inspect(missing)}"
    end

    if extra != [] do
      raise ArgumentError,
            "GoodBase.PgRest.Resource :permissions lists operations excluded from :allow: #{inspect(extra)}"
    end
  end

  defp validate_account_scoped!(opts) do
    case Keyword.get(opts, :account_scoped, true) do
      value when is_boolean(value) ->
        value

      other ->
        raise ArgumentError,
              "GoodBase.PgRest.Resource :account_scoped must be a boolean, got: #{inspect(other)}"
    end
  end

  defp validate_account_field!(opts) do
    case Keyword.get(opts, :account_field, :account_id) do
      field when is_atom(field) and not is_nil(field) ->
        field

      other ->
        raise ArgumentError,
              "GoodBase.PgRest.Resource :account_field must be an atom, got: #{inspect(other)}"
    end
  end

  defp validate_writable_vs_account!(opts, true, account_field) do
    case Keyword.get(opts, :writable, :all) do
      fields when is_list(fields) ->
        if account_field in fields do
          raise ArgumentError,
                "GoodBase.PgRest.Resource cannot list #{inspect(account_field)} in :writable when account_scoped: true"
        end

      _other ->
        :ok
    end
  end

  defp validate_writable_vs_account!(_opts, false, _account_field), do: :ok
end
