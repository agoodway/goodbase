defmodule GoodBase.Authorization do
  @moduledoc """
  Roles and permissions within an account.

  An account seeds three roles (Owner, Admin and Member) from the permission
  catalog. A member's permissions are the union of the grants of the roles
  they hold; holding Owner grants the whole catalog. This module seeds roles,
  resolves what a member holds, and answers read-side checks.

  `can?/2` reads a loaded `GoodBase.Accounts.Scope` and is meant for display.
  `authorize/2` re-resolves from the database and is the check to use before
  acting.

  ## Guarded writes

  Every write goes through `permission_transaction/3` or
  `change_permissions/3`, which re-resolve the caller inside the transaction,
  so a stale scope cannot authorize. Role and assignment changes follow the
  escalation rule: the caller must hold every permission of any role they
  create, edit, delete, give or take away, and only an owner touches Owner.

  ## Locking

  Inside a transaction the account row is locked first, in its own statement,
  before any role or membership row. `permission_transaction/3` takes it
  `FOR SHARE`; `change_permissions/3` takes it `FOR NO KEY UPDATE`, which
  conflicts with `FOR SHARE`. So role and assignment changes in one account
  run one at a time, wait for writes that already authorized, and make later
  writes re-resolve after them. Every path in this module takes the account
  row before any other, so these waits cannot deadlock. A scope that
  impersonates (`GoodBase.Accounts.Impersonation`) then locks its
  impersonation row `FOR SHARE` and is `:unauthorized` once that row has
  ended or expired; ending a row locks only that row. A scope authenticated by
  a service account credential likewise locks that credential row. A
  `permission_transaction/3` function must not update the account row or call
  `change_permissions/3` (it holds the share lock and would wait on itself or
  on a concurrent change); changes to the account row itself go through
  `change_permissions/3`.

  ## Broadcasts

  `change_permissions/3` broadcasts `{:permissions_changed, account_id}` on
  `permissions_topic/1` after the outermost managed transaction commits.
  Use `account_write_transaction/3` to wrap domain operations that may
  themselves change account settings or permissions.
  """

  import Ecto.Query, warn: false

  require Logger

  alias GoodBase.Accounts.{Account, AccountUser, AdminApiKey, Scope, User}
  alias GoodBase.Audit

  alias GoodBase.Authorization.{
    AccountPermission,
    AccountUserRole,
    Catalog,
    Execution,
    ExecutionEvent,
    Policy,
    Role,
    RolePermission
  }

  alias GoodBase.Plugins.Store
  alias GoodBase.Repo
  alias GoodBase.ServiceAccounts.Credentials

  @type resolved :: %{
          account_user: AccountUser.t() | nil,
          owner?: boolean(),
          permissions: MapSet.t(String.t()),
          granted_permissions: MapSet.t(String.t()),
          allowed_permissions: MapSet.t(String.t())
        }

  @seeds [
    {:owner, "Owner", "Full access to the account"},
    {:admin, "Admin", "Manages users and roles"},
    {:member, "Member", "Standard access"}
  ]

  ## Seeding

  @doc """
  Seeds Owner, Admin and Member followed by custom role templates. Owner
  has no grants because holding it grants the whole catalog; Admin and Member
  get the catalog's default permissions.

  Call inside a transaction when the roles must be created atomically with
  the account.
  """
  @spec seed_roles(Account.t()) :: {:ok, [Role.t()]} | {:error, Ecto.Changeset.t()}
  def seed_roles(%Account{} = account) do
    custom = Enum.map(Catalog.role_templates(), &{&1.key, &1.name, &1.description})

    Enum.reduce_while(@seeds ++ custom, {:ok, []}, fn {key, name, description}, {:ok, acc} ->
      case insert_template_role(account, key, name, description) do
        {:ok, role} -> {:cont, {:ok, [role | acc]}}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
    |> case do
      {:ok, roles} -> {:ok, Enum.reverse(roles)}
      error -> error
    end
  end

  defp insert_template_role(account, key, name, description) do
    %Role{account_id: account.id, template_key: to_string(key), role_permissions: []}
    |> Role.changeset(%{name: name, description: description, permissions: template(key)})
    |> Repo.insert()
  end

  defp template(:owner), do: []
  defp template(key), do: Catalog.template(key)

  @doc "Seeds all default roles for a new account."
  @spec seed_roles_for_account(Account.t()) :: {:ok, [Role.t()]} | {:error, Ecto.Changeset.t()}
  def seed_roles_for_account(account), do: seed_roles(account)

  @doc """
  Returns the account's role seeded from the template `key`, or `nil`.
  """
  @spec template_role(Ecto.UUID.t(), String.t()) :: Role.t() | nil
  def template_role(account_id, key) do
    Repo.get_by(Role, account_id: account_id, template_key: key)
  end

  @doc """
  Assigns roles to a membership without any permission check. For seeds,
  fixtures and account creation, where there is no acting member yet.
  """
  @spec assign_initial_roles(AccountUser.t(), [Role.t()]) :: :ok
  def assign_initial_roles(%AccountUser{} = account_user, roles) do
    for role <- roles do
      Repo.insert!(%AccountUserRole{
        account_id: account_user.account_id,
        account_user_id: account_user.id,
        role_id: role.id
      })
    end

    :ok
  end

  @doc """
  The catalog permissions the account is allowed to use in its roles.

  An account in `:all` mode can use the whole catalog. An account in `:custom`
  mode is limited to its `account_permissions` rows that are still in the
  catalog; newly added catalog permissions stay disabled until explicitly
  enabled for that account.

  Always reads `permission_mode` from the database unless given a `Scope`
  whose `allowed_permissions` is already loaded.
  """
  @spec allowed_permissions(Scope.t() | Account.t() | Ecto.UUID.t()) :: MapSet.t(String.t())
  def allowed_permissions(%Scope{allowed_permissions: %MapSet{} = allowed}), do: allowed

  def allowed_permissions(%Scope{account: %Account{id: account_id}}),
    do: allowed_permissions(account_id)

  def allowed_permissions(%Scope{}), do: MapSet.new()
  def allowed_permissions(%Account{id: account_id}), do: allowed_permissions(account_id)

  def allowed_permissions(account_id) when is_binary(account_id) do
    case account_permission_config(account_id) do
      {:ok, %{permissions: permissions}} -> permissions
      {:error, :not_found} -> MapSet.new()
    end
  end

  @doc """
  Returns the account's permission mode (`:all` or `:custom`) and the set of
  catalog permissions currently allowed for it.
  """
  @spec account_permission_config(Account.t() | Ecto.UUID.t()) ::
          {:ok, %{mode: :all | :custom, permissions: MapSet.t(String.t())}}
          | {:error, :not_found}
  def account_permission_config(%Account{id: account_id}),
    do: account_permission_config(account_id)

  def account_permission_config(account_id) when is_binary(account_id) do
    with {:ok, id} <- Ecto.UUID.cast(account_id),
         {:ok, {_status, mode, allowed}} <- fetch_account_permission_state(id) do
      {:ok, %{mode: mode, permissions: allowed}}
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_account_permission_state(account_id) do
    case Repo.all(
           from a in Account,
             left_join: ap in AccountPermission,
             on: ap.account_id == a.id,
             where: a.id == ^account_id,
             select: {a.status, a.permission_mode, ap.permission}
         ) do
      [] ->
        {:error, :not_found}

      [{status, :all, _permission} | _rest] ->
        {:ok, {status, :all, Catalog.names()}}

      [{status, :custom, _permission} | _rest] = rows ->
        stored =
          for {_status, _mode, permission} <- rows,
              permission != nil,
              into: MapSet.new(),
              do: permission

        {:ok, {status, :custom, MapSet.intersection(stored, Catalog.names())}}
    end
  end

  @doc """
  Catalog permissions grouped by feature, filtered to those allowed for the
  given scope, account, or account id. Features with no allowed permissions
  are omitted.
  """
  @spec allowed_grouped(Scope.t() | Account.t() | Ecto.UUID.t()) ::
          [{module(), [GoodBase.Authorization.Permission.t()]}]
  def allowed_grouped(target) do
    allowed = allowed_permissions(target)

    for {feature, permissions} <- Catalog.grouped(),
        kept = Enum.filter(permissions, &MapSet.member?(allowed, &1.name)),
        kept != [],
        do: {feature, kept}
  end

  @doc """
  Maps each catalog permission name granted by any role in `account_id` to the
  number of roles that grant it. Owner is not counted because it holds the
  account's allowed set implicitly without `role_permissions` rows.
  """
  @spec role_permission_counts(Ecto.UUID.t()) :: %{String.t() => non_neg_integer()}
  def role_permission_counts(account_id) when is_binary(account_id) do
    catalog_names = Catalog.names() |> MapSet.to_list()

    from(rp in RolePermission,
      join: r in Role,
      on: r.id == rp.role_id,
      where: r.account_id == ^account_id and rp.permission in ^catalog_names,
      group_by: rp.permission,
      select: {rp.permission, count(rp.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Sets an account's permission mode (`:all` or `:custom`) and, in `:custom`
  mode, its complete allowlist of catalog permission names.

  Unguarded: for user-app billing hooks, onboarding, seeds, and tests. For
  superadmin UI actions, use `update_account_permissions/4`.

  Existing `role_permissions` rows outside the new allowlist are kept in place
  and soft-masked during resolution and role editing. Locks the account row
  `FOR NO KEY UPDATE`, optionally records `account.permissions_updated` when
  `:scope` is passed, and broadcasts `{:permissions_changed, account.id}`
  after commit.
  """
  @spec set_account_permissions(Account.t(), :all | :custom, [String.t()], keyword()) ::
          {:ok, Account.t()}
          | {:error, :not_found | :invalid_mode | :invalid_permissions}
  def set_account_permissions(%Account{} = account, mode, permissions \\ [], opts \\ []) do
    with :ok <- validate_permission_mode(mode),
         {:ok, normalized} <- validate_allowed_permissions(mode, permissions) do
      outer? = Repo.in_transaction?()
      scope = Keyword.get(opts, :scope)

      with {:ok, updated} <- persist_account_permissions(account.id, mode, normalized, scope) do
        maybe_warn_outer_transaction(outer?, account.id)
        broadcast_permissions_changed(account.id)
        {:ok, updated}
      end
    end
  end

  defp persist_account_permissions(account_id, mode, normalized, scope) do
    Repo.transaction(fn ->
      with {:ok, locked} <- lock_account_for_update(account_id),
           {:ok, {_status, _mode, prev_allowed}} <- fetch_account_permission_state(locked.id),
           {:ok, updated} <-
             locked |> Ecto.Changeset.change(permission_mode: mode) |> Repo.update() do
        sync_account_permissions(updated.id, mode, normalized)

        maybe_audit_account_permissions(
          scope,
          updated,
          locked.permission_mode,
          prev_allowed,
          mode,
          normalized
        )

        updated
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp maybe_warn_outer_transaction(false, _account_id), do: :ok

  defp maybe_warn_outer_transaction(true, account_id) do
    Logger.warning(
      "Account permission change for #{account_id} broadcast inside an outer " <>
        "transaction, before it commits; call set_account_permissions outside transactions"
    )
  end

  @doc """
  Superadmin-guarded wrapper around `set_account_permissions/4`.

  Re-verifies superadmin status from the database, records an audit log entry,
  and broadcasts `{:permissions_changed, account_id}` on commit.
  """
  @spec update_account_permissions(Scope.t() | nil, term(), :all | :custom, [String.t()]) ::
          {:ok, Account.t()}
          | {:error, :unauthorized | :not_found | :invalid_mode | :invalid_permissions}
  def update_account_permissions(scope, account_id, mode, permissions \\ []) do
    with :ok <- guard_superadmin(scope),
         {:ok, id} <- cast_account_id(account_id),
         %Account{} = account <- Repo.get(Account, id) || {:error, :not_found} do
      set_account_permissions(account, mode, permissions, scope: scope)
    end
  end

  defp guard_superadmin(%Scope{
         service_account: nil,
         execution: nil,
         impersonator: nil,
         user: %User{id: id, superadmin: true}
       }) do
    if Repo.exists?(from u in User, where: u.id == ^id and u.superadmin),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp guard_superadmin(_scope), do: {:error, :unauthorized}

  defp cast_account_id(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp cast_account_id(_id), do: {:error, :not_found}

  defp validate_permission_mode(mode) when mode in [:all, :custom], do: :ok
  defp validate_permission_mode(_mode), do: {:error, :invalid_mode}

  defp validate_allowed_permissions(:all, _permissions), do: {:ok, MapSet.new()}

  defp validate_allowed_permissions(:custom, permissions) when is_list(permissions) do
    catalog = Catalog.names()

    if Enum.all?(permissions, &(is_binary(&1) and MapSet.member?(catalog, &1))) do
      {:ok, MapSet.new(permissions)}
    else
      {:error, :invalid_permissions}
    end
  end

  defp validate_allowed_permissions(:custom, _permissions), do: {:error, :invalid_permissions}

  defp lock_account_for_update(account_id) do
    case Repo.one(from a in Account, where: a.id == ^account_id, lock: "FOR NO KEY UPDATE") do
      %Account{} = account -> {:ok, account}
      nil -> {:error, :not_found}
    end
  end

  defp sync_account_permissions(account_id, :all, _requested) do
    Repo.delete_all(from ap in AccountPermission, where: ap.account_id == ^account_id)
    :ok
  end

  defp sync_account_permissions(account_id, :custom, requested_set) do
    requested_list = MapSet.to_list(requested_set)

    Repo.delete_all(
      from ap in AccountPermission,
        where: ap.account_id == ^account_id and ap.permission not in ^requested_list
    )

    now = DateTime.utc_now(:second)

    rows =
      for permission <- requested_list do
        %{
          id: Ecto.UUID.generate(),
          account_id: account_id,
          permission: permission,
          inserted_at: now,
          updated_at: now
        }
      end

    for chunk <- Enum.chunk_every(rows, 1000) do
      Repo.insert_all(AccountPermission, chunk,
        on_conflict: :nothing,
        conflict_target: [:account_id, :permission]
      )
    end

    :ok
  end

  defp maybe_audit_account_permissions(nil, _account, _prev_mode, _prev, _mode, _requested),
    do: :ok

  defp maybe_audit_account_permissions(
         %Scope{} = scope,
         %Account{} = account,
         prev_mode,
         prev_allowed,
         mode,
         requested
       ) do
    next_allowed = if mode == :all, do: Catalog.names(), else: requested

    added = next_allowed |> MapSet.difference(prev_allowed) |> MapSet.to_list() |> Enum.sort()
    removed = prev_allowed |> MapSet.difference(next_allowed) |> MapSet.to_list() |> Enum.sort()

    if prev_mode != mode or added != [] or removed != [] do
      Audit.log(
        %{scope | account: account},
        "account.permissions_updated",
        {"account", account.id},
        metadata: %{
          "previous_mode" => Atom.to_string(prev_mode),
          "mode" => Atom.to_string(mode),
          "added" => added,
          "removed" => removed
        }
      )
    else
      :ok
    end
  end

  ## Resolving

  @doc """
  Works out what the user holds in the account, from the database.

  Holding Owner gives `owner?: true` and every permission allowed for the
  account. Otherwise the permissions are the union of the roles' grants,
  limited to the account's allowed catalog permissions. A user who is not a
  member, or a suspended account, is unauthorized.
  """
  @spec resolve(User.t(), Account.t()) :: {:ok, resolved()} | {:error, :unauthorized}
  def resolve(%User{} = user, %Account{} = account) do
    with {:ok, allowed} <- active_allowed_permissions(account.id),
         %AccountUser{} = account_user <-
           Repo.one(
             from au in AccountUser,
               where: au.user_id == ^user.id and au.account_id == ^account.id,
               where: is_nil(au.locked_at)
           ) do
      {:ok, build_resolved(account_user, allowed)}
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp active_allowed_permissions(account_id) do
    case fetch_account_permission_state(account_id) do
      {:ok, {:active, _mode, allowed}} -> {:ok, allowed}
      _other -> {:error, :unauthorized}
    end
  end

  defp build_resolved(account_user, allowed) do
    rows =
      Repo.all(
        from aur in AccountUserRole,
          join: r in Role,
          on: r.id == aur.role_id,
          left_join: rp in assoc(r, :role_permissions),
          where: aur.account_user_id == ^account_user.id,
          select: {r.template_key, rp.permission}
      )

    if Enum.any?(rows, fn {key, _permission} -> key == "owner" end) do
      %{
        account_user: account_user,
        owner?: true,
        permissions: allowed,
        granted_permissions: Catalog.names(),
        allowed_permissions: allowed
      }
    else
      granted =
        for {_key, permission} <- rows, permission != nil, into: MapSet.new(), do: permission

      granted_catalog = MapSet.intersection(granted, Catalog.names())

      %{
        account_user: account_user,
        owner?: false,
        permissions: MapSet.intersection(granted_catalog, allowed),
        granted_permissions: granted_catalog,
        allowed_permissions: allowed
      }
    end
  end

  @doc """
  The subset of `user_ids` who are members of `account_id` and, when
  `permission` is not nil, hold it (an Owner holder does when the permission
  is allowed for the account). Raises `ArgumentError` for a permission outside
  the catalog.
  """
  @spec member_user_ids(String.t(), [String.t()], String.t() | nil) :: MapSet.t(String.t())
  def member_user_ids(_account_id, [], _permission), do: MapSet.new()

  def member_user_ids(account_id, user_ids, nil) do
    from(au in AccountUser,
      where: au.account_id == ^account_id and au.user_id in ^user_ids,
      where: is_nil(au.locked_at),
      select: au.user_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  def member_user_ids(account_id, user_ids, permission) do
    Catalog.fetch!(permission)

    if MapSet.member?(allowed_permissions(account_id), permission) do
      from(au in AccountUser,
        join: aur in AccountUserRole,
        on: aur.account_user_id == au.id,
        join: r in Role,
        on: r.id == aur.role_id,
        left_join: rp in RolePermission,
        on: rp.role_id == r.id and rp.permission == ^permission,
        where: au.account_id == ^account_id and au.user_id in ^user_ids,
        where: is_nil(au.locked_at),
        where: r.template_key == "owner" or not is_nil(rp.id),
        distinct: true,
        select: au.user_id
      )
      |> Repo.all()
      |> MapSet.new()
    else
      MapSet.new()
    end
  end

  @doc """
  Fills the scope's account, membership and permissions for the account.
  """
  @spec load_scope(Scope.t(), Account.t()) :: {:ok, Scope.t()} | {:error, :unauthorized}
  def load_scope(
        %Scope{service_account: nil, execution: nil, user: %User{} = user} = scope,
        %Account{} = account
      ) do
    with {:ok, resolved} <- resolve(user, account) do
      loaded = scope |> Map.merge(resolved) |> Map.put(:account, account)
      {:ok, Scope.apply_loaders(loaded, :account)}
    end
  end

  def load_scope(%Scope{}, %Account{}), do: {:error, :unauthorized}

  @doc "Loads an internal principal through a configured, live execution resolver."
  defdelegate load_execution_scope(account_id, principal, binding), to: Execution, as: :load

  ## Checks

  @doc """
  Whether the scope holds the permission, read from the scope as loaded.
  Raises `ArgumentError` for a name outside the catalog.

  False for `nil` and for a scope without an account. This can be stale; use
  `authorize/2` before acting.
  """
  @spec can?(Scope.t() | nil, String.t()) :: boolean()
  def can?(scope, permission), do: can?(scope, permission, nil)

  @doc "Checks a resource against the loaded grants and all policies."
  @spec can?(Scope.t() | nil, String.t(), term()) :: boolean()
  def can?(
        %Scope{execution: e, service_account: s, service_credential: c} = scope,
        permission,
        resource
      )
      when not is_nil(e) or not is_nil(s) or not is_nil(c),
      do: match?({:ok, _}, authorize(scope, permission, resource))

  def can?(scope, permission, resource) do
    Catalog.fetch!(permission)

    loaded_grant?(scope, permission) and impersonation_current?(scope) and
      Policy.check(scope, permission, resource) == :ok
  end

  defp impersonation_current?(%Scope{impersonator: nil}), do: true

  defp impersonation_current?(%Scope{impersonator: %{expires_at: %DateTime{} = expires}}),
    do: DateTime.compare(expires, DateTime.utc_now()) == :gt

  defp impersonation_current?(_), do: false

  defp loaded_grant?(scope, permission) do
    case scope do
      %Scope{
        account: %Account{status: :active},
        admin_api_key: %{cross_account: true},
        user: %User{superadmin: true},
        impersonator: nil
      } ->
        true

      %Scope{admin_api_key: %{}} ->
        false

      %Scope{account: %Account{status: :active}, permissions: permissions} ->
        MapSet.member?(permissions, permission)

      _ ->
        false
    end
  end

  @doc """
  Re-resolves the scope's user in its account from the database and checks the
  permission. For a cross-account admin API key scope, re-checks the persisted
  key, expiry, superadmin status, cross-account grant, and active target
  account without inventing a membership. Raises `ArgumentError` for a name
  outside the catalog.
  """
  @spec authorize(Scope.t() | nil, String.t()) :: {:ok, resolved()} | {:error, term()}
  def authorize(scope, permission), do: authorize(scope, permission, nil)

  @doc "Re-checks database grants before running policies for a resource."
  @spec authorize(Scope.t() | nil, String.t(), term()) :: {:ok, resolved()} | {:error, term()}
  def authorize(%Scope{execution: nil, service_credential: c} = scope, permission, resource)
      when not is_nil(c) do
    Catalog.fetch!(permission)
    Credentials.authorize(scope, permission, resource)
  end

  def authorize(%Scope{execution: e, service_account: s} = scope, permission, resource)
      when not is_nil(e) or not is_nil(s), do: Execution.authorize(scope, permission, resource)

  def authorize(scope, permission, resource) do
    Catalog.fetch!(permission)

    with {:ok, resolved} <- resolve_grant(scope, permission),
         :ok <- verify_impersonation(scope),
         :ok <- Policy.check(Map.merge(scope, resolved), permission, resource) do
      {:ok, resolved}
    end
  end

  defp verify_impersonation(%Scope{impersonator: nil}), do: :ok

  defp verify_impersonation(%Scope{impersonator: %{impersonation_id: id}}) do
    query =
      from i in GoodBase.Accounts.Impersonation,
        where: i.id == ^id and is_nil(i.ended_at) and i.expires_at > ^DateTime.utc_now()

    if Repo.exists?(query), do: :ok, else: {:error, :unauthorized}
  end

  defp verify_impersonation(_), do: {:error, :unauthorized}

  defp resolve_grant(scope, permission) do
    case scope do
      %Scope{
        admin_api_key: %{id: key_id, cross_account: true},
        user: %User{id: user_id},
        account: %Account{id: account_id},
        impersonator: nil
      } ->
        authorize_admin_api_key(key_id, user_id, account_id)

      %Scope{admin_api_key: %{}} ->
        {:error, :unauthorized}

      %Scope{user: %User{} = user, account: %Account{} = account} ->
        with {:ok, resolved} <- resolve(user, account),
             true <- MapSet.member?(resolved.permissions, permission) do
          {:ok, resolved}
        else
          _ -> {:error, :unauthorized}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp authorize_admin_api_key(key_id, user_id, account_id) do
    now = DateTime.utc_now()

    account_active? =
      Repo.exists?(from a in Account, where: a.id == ^account_id and a.status == :active)

    key_valid? =
      Repo.exists?(
        from k in AdminApiKey,
          join: u in assoc(k, :admin_user),
          where:
            k.id == ^key_id and k.admin_user_id == ^user_id and k.status == :active and
              k.cross_account == true,
          where: k.expires_at > ^now,
          where: u.superadmin == true and not is_nil(u.confirmed_at)
      )

    if account_active? and key_valid? do
      catalog = Catalog.names()

      {:ok,
       %{
         account_user: nil,
         owner?: false,
         permissions: catalog,
         granted_permissions: catalog,
         allowed_permissions: catalog
       }}
    else
      {:error, :unauthorized}
    end
  end

  @doc """
  Whether the holder may give out or modify the role: for Owner only an owner;
  otherwise an owner covers every non-owner role, and a non-owner must hold
  every in-catalog permission the role grants (including grants currently
  soft-masked by a `:custom` account allowlist, so masking cannot let a
  lower-privileged member escalate into a role that regains the permission
  later). Grants of permissions that have left the catalog are ignored. The
  role's `role_permissions` must be loaded.
  """
  @spec covers_role?(resolved() | Scope.t(), Role.t()) :: boolean()
  def covers_role?(%{owner?: owner?, permissions: permissions} = holder, %Role{} = role) do
    cond do
      Role.owner?(role) ->
        owner?

      owner? ->
        true

      true ->
        holder_grants = Map.get(holder, :granted_permissions) || permissions
        role |> catalog_grants() |> Enum.all?(&MapSet.member?(holder_grants, &1))
    end
  end

  defp catalog_grants(role) do
    catalog = Catalog.names()
    role |> Role.permission_names() |> Enum.filter(&MapSet.member?(catalog, &1))
  end

  ## Impersonation

  @impersonate "members:impersonate"

  @doc """
  Whether the scope's caller may act as the user `target_user_id` in the
  scope's account (`GoodBase.Accounts.Impersonation`), from the database:

    1. the caller is a member who isn't impersonating and holds
       `members:impersonate`, otherwise `:forbidden` for any target, so a
       caller without the right learns nothing about who is a member;
    2. the target is another member of the account, otherwise `:not_found`;
    3. the caller covers every role the target holds (`covers_role?/2`), so
       only an owner impersonates an owner, otherwise `:forbidden`.

  Starting, the per-request re-check and the Users page all use this rule.
  """
  @spec authorize_impersonation(Scope.t() | nil, term()) ::
          {:ok, %{impersonator: AccountUser.t(), target: AccountUser.t(), target_user: User.t()}}
          | {:error, :not_found | :forbidden}
  def authorize_impersonation(scope, target_user_id) do
    with {:ok, resolved} <- impersonator_authority(scope),
         {:ok, target} <- impersonation_target(scope, target_user_id),
         true <- covers_member?(resolved, target) || {:error, :forbidden} do
      {:ok, %{impersonator: resolved.account_user, target: target, target_user: target.user}}
    end
  end

  @doc """
  The users among `user_ids` the scope's caller may impersonate: exactly
  those `authorize_impersonation/2` accepts, decided in two queries for a
  list of members. Empty when the caller may not impersonate at all.
  """
  @spec impersonatable_user_ids(Scope.t() | nil, [term()]) :: MapSet.t(Ecto.UUID.t())
  def impersonatable_user_ids(scope, user_ids) do
    case impersonator_authority(scope) do
      {:ok, resolved} ->
        ids =
          for id <- user_ids, {:ok, id} <- [Ecto.UUID.cast(id || "")], id != scope.user.id, do: id

        from(au in AccountUser,
          where: au.account_id == ^scope.account.id and au.user_id in ^ids,
          where: is_nil(au.locked_at),
          preload: [roles: :role_permissions]
        )
        |> Repo.all()
        |> Enum.filter(&covers_member?(resolved, &1))
        |> MapSet.new(& &1.user_id)

      {:error, :forbidden} ->
        MapSet.new()
    end
  end

  defp impersonator_authority(
         %Scope{service_account: nil, execution: nil, impersonator: nil, account: %Account{}} =
           scope
       ) do
    case authorize(scope, @impersonate) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, :unauthorized} -> {:error, :forbidden}
    end
  end

  defp impersonator_authority(_scope), do: {:error, :forbidden}

  defp impersonation_target(scope, target_user_id) do
    with {:ok, id} <- Ecto.UUID.cast(target_user_id || ""),
         true <- id != scope.user.id,
         %AccountUser{} = target <-
           Repo.one(
             from au in AccountUser,
               where: au.account_id == ^scope.account.id and au.user_id == ^id,
               where: is_nil(au.locked_at),
               preload: [:user, roles: :role_permissions]
           ) do
      {:ok, target}
    else
      _ -> {:error, :not_found}
    end
  end

  defp covers_member?(resolved, target), do: Enum.all?(target.roles, &covers_role?(resolved, &1))

  ## Guarded writes

  @doc """
  Runs `fun.(resolved)` in a transaction once the caller holds `permission`.

  The account row is locked `FOR SHARE` first, then the caller is re-resolved
  from the database, so a stale scope is `{:error, :unauthorized}` and `fun`
  does not run. The transaction commits on `{:ok, value}` and rolls back on
  `{:error, reason}`. Raises `ArgumentError` for a name outside the catalog.
  """
  @spec permission_transaction(
          Scope.t() | nil,
          String.t(),
          (resolved() -> {:ok, term()} | {:error, term()})
        ) :: {:ok, term()} | {:error, term()}
  def permission_transaction(scope, permission, fun) when is_function(fun, 1) do
    permission_transaction(scope, permission, nil, fun)
  end

  @doc "Checks a resource under the same account lock as the write."
  @spec permission_transaction(Scope.t() | nil, String.t(), term(), (resolved() ->
                                                                       {:ok, term()}
                                                                       | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def permission_transaction(scope, permission, resource, fun) when is_function(fun, 1) do
    Catalog.fetch!(permission)
    guarded_transaction(scope, permission, :share, resource, fun)
  end

  @doc """
  Authorizes a composite operation that can include account-row writes.
  Acquires the change lock up front so nested domain operations never
  upgrade a shared lock. The domain operation owns its own broadcasts.
  """
  @spec account_write_transaction(Scope.t() | nil, String.t(), (resolved() ->
                                                                  {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def account_write_transaction(%Scope{execution: e, service_account: s}, _, _)
      when not is_nil(e) or not is_nil(s), do: {:error, :unauthorized}

  def account_write_transaction(scope, permission, fun) when is_function(fun, 1) do
    Catalog.fetch!(permission)
    guarded_transaction(scope, permission, :change, nil, fun)
  end

  @doc """
  Like `permission_transaction/3`, for changes to roles, assignments and
  ownership: the account row is locked `FOR NO KEY UPDATE`, and after a
  successful commit `{:permissions_changed, account_id}` is broadcast on
  `permissions_topic/1`. See "Locking" and "Broadcasts" in the moduledoc.
  """
  @spec change_permissions(
          Scope.t() | nil,
          String.t(),
          (resolved() -> {:ok, term()} | {:error, term()})
        ) :: {:ok, term()} | {:error, term()}
  def change_permissions(scope, permission, fun) when is_function(fun, 1) do
    with {:ok, _} = result <- account_write_transaction(scope, permission, fun) do
      Repo.after_commit(fn -> broadcast_permissions_changed(scope.account.id) end)
      result
    end
  end

  @doc "Checks for a current, unlocked account membership without a permission requirement."
  @spec authorize_member(Scope.t() | nil) :: {:ok, resolved()} | {:error, :unauthorized}
  def authorize_member(
        %Scope{
          service_account: nil,
          service_credential: nil,
          execution: nil,
          admin_api_key: nil,
          user: %User{} = user,
          account: %Account{} = account
        } = scope
      ) do
    with :ok <- verify_impersonation(scope), do: resolve(user, account)
  end

  def authorize_member(_), do: {:error, :unauthorized}

  @doc "Re-checks active membership under the account lock before a member-only write."
  @spec member_transaction(Scope.t() | nil, (resolved() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def member_transaction(scope, fun) when is_function(fun, 1),
    do: guarded_transaction(scope, :member_only, :share, nil, fun)

  @doc """
  Runs `fun` for a live service account credential under the account and
  credential locks, for writes that need no permission. Any other scope is
  `{:error, :unauthorized}`.
  """
  @spec service_transaction(Scope.t() | nil, (resolved() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def service_transaction(scope, fun) when is_function(fun, 1),
    do: guarded_transaction(scope, :service_only, :share, nil, fun)

  defp authorize_locked(scope, :member_only, _), do: authorize_member(scope)
  defp authorize_locked(scope, :service_only, _), do: Credentials.verify_scope(scope)
  defp authorize_locked(scope, permission, resource), do: authorize(scope, permission, resource)

  defp guarded_transaction(scope, permission, lock_mode, resource, fun) do
    Repo.transaction(fn ->
      with :ok <- lock_account(scope, lock_mode),
           :ok <- lock_impersonation(scope),
           :ok <- lock_admin_api_key(scope),
           :ok <- lock_service_credential(scope),
           {:ok, resolved} <- authorize_locked(scope, permission, resource),
           {:ok, value} <- fun.(resolved),
           :ok <- ExecutionEvent.record(scope, permission) do
        value
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc "Takes the account's shared access lock inside a transaction, before checking membership."
  @spec lock_account_for_access(Account.t()) :: :ok | {:error, :unauthorized}
  def lock_account_for_access(%Account{id: account_id}) do
    :ok = Store.installation_lock()

    from(a in Account, where: a.id == ^account_id, lock: "FOR SHARE", select: a.id)
    |> Repo.one()
    |> locked()
  end

  defp lock_account(%Scope{account: %Account{} = account}, :share),
    do: lock_account_for_access(account)

  defp lock_account(%Scope{account: %Account{id: account_id}}, :change) do
    :ok = Store.installation_lock()

    from(a in Account, where: a.id == ^account_id, lock: "FOR NO KEY UPDATE", select: a.id)
    |> Repo.one()
    |> locked()
  end

  defp lock_account(_scope, _mode), do: {:error, :unauthorized}

  defp locked(nil), do: {:error, :unauthorized}
  defp locked(_id), do: :ok

  # A scope built while impersonating writes only while its row is open and
  # unexpired. The share lock makes a stop wait for this write, or this
  # write see the stop.
  defp lock_impersonation(%Scope{impersonator: %{impersonation_id: id}}) do
    from(i in GoodBase.Accounts.Impersonation,
      where: i.id == ^id and is_nil(i.ended_at) and i.expires_at > ^DateTime.utc_now(),
      lock: "FOR SHARE",
      select: i.id
    )
    |> Repo.one()
    |> locked()
  end

  defp lock_impersonation(_scope), do: :ok

  # A scope authenticated by an admin API key locks the user row then the key
  # row `FOR SHARE`, matching the `users -> admin_api_keys` lock order of revocation
  # and demotion so neither can race past an in-flight write.
  defp lock_admin_api_key(%Scope{
         admin_api_key: %{id: key_id, cross_account: true},
         user: %User{id: user_id},
         impersonator: nil
       }) do
    now = DateTime.utc_now()

    with :ok <-
           from(u in User,
             where: u.id == ^user_id and u.superadmin == true and not is_nil(u.confirmed_at),
             lock: "FOR SHARE",
             select: u.id
           )
           |> Repo.one()
           |> locked() do
      from(k in AdminApiKey,
        where:
          k.id == ^key_id and k.admin_user_id == ^user_id and k.status == :active and
            k.cross_account == true and k.expires_at > ^now,
        lock: "FOR SHARE",
        select: k.id
      )
      |> Repo.one()
      |> locked()
    end
  end

  defp lock_admin_api_key(%Scope{admin_api_key: %{}}), do: {:error, :unauthorized}
  defp lock_admin_api_key(_scope), do: :ok

  defp lock_service_credential(%Scope{service_credential: nil}), do: :ok
  defp lock_service_credential(%Scope{} = scope), do: Credentials.lock(scope)

  @doc "The PubSub topic permission changes in `account_id` are broadcast on."
  @spec permissions_topic(String.t()) :: String.t()
  def permissions_topic(account_id), do: "account:#{account_id}:permissions"

  @doc "Subscribes the calling process to permission changes in `account_id`."
  @spec subscribe(String.t()) :: :ok
  def subscribe(account_id) do
    :ok = Phoenix.PubSub.subscribe(GoodBase.PubSub, permissions_topic(account_id))
  end

  @doc """
  Broadcasts `{:permissions_changed, account_id}` on `permissions_topic/1` so
  open LiveViews for the account re-check access and permissions. Call only
  after the write transaction commits.
  """
  @spec broadcast_permissions_changed(String.t()) :: :ok
  def broadcast_permissions_changed(account_id) do
    :ok =
      Phoenix.PubSub.broadcast(
        GoodBase.PubSub,
        permissions_topic(account_id),
        {:permissions_changed, account_id}
      )
  end

  ## Roles

  @doc """
  Lists the scope's account's roles with `role_permissions` loaded and
  `member_count` set: Owner, Admin, Member, then the rest by name.

  Unguarded; callers gate with `can?/2`.
  """
  @spec list_roles(Scope.t()) :: [Role.t()]
  def list_roles(%Scope{account: %Account{id: account_id}}) do
    account_id
    |> roles_query()
    |> order_roles()
    |> Repo.all()
  end

  @doc """
  Orders a roles query: Owner, Admin, Member, then the rest by name. The one
  ordering used wherever roles are listed.
  """
  @spec order_roles(Ecto.Queryable.t()) :: Ecto.Query.t()
  def order_roles(query) do
    order_by(query, [r],
      asc:
        fragment(
          "CASE ? WHEN 'owner' THEN 0 WHEN 'admin' THEN 1 WHEN 'member' THEN 2 ELSE 3 END",
          r.template_key
        ),
      asc: fragment("lower(?)", r.name)
    )
  end

  @doc """
  Gets a role of the scope's account with `role_permissions` and
  `member_count`. A role of another account or a non-UUID id is `:not_found`.
  """
  @spec get_role(Scope.t(), String.t()) :: {:ok, Role.t()} | {:error, :not_found}
  def get_role(%Scope{account: %Account{id: account_id}}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Role{} = role <- account_id |> roles_query() |> where([r], r.id == ^id) |> Repo.one() do
      {:ok, role}
    else
      _ -> {:error, :not_found}
    end
  end

  defp roles_query(account_id) do
    counts =
      from aur in AccountUserRole,
        where: aur.account_id == ^account_id,
        group_by: aur.role_id,
        select: %{role_id: aur.role_id, count: count(aur.id)}

    from r in Role,
      where: r.account_id == ^account_id,
      left_join: c in subquery(counts),
      on: c.role_id == r.id,
      select_merge: %{member_count: coalesce(c.count, 0)},
      preload: [role_permissions: ^from(rp in RolePermission, order_by: rp.permission)]
  end

  @doc """
  Returns a changeset for the role form. See `GoodBase.Authorization.Role.changeset/2`.
  """
  @spec change_role(Role.t(), map()) :: Ecto.Changeset.t()
  def change_role(%Role{} = role, attrs \\ %{}), do: Role.changeset(role, attrs)

  @doc """
  Creates a role in the scope's account. Needs `roles:manage`, and the caller
  must hold every permission the role grants.
  """
  @spec create_role(Scope.t(), map()) ::
          {:ok, Role.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def create_role(scope, attrs) do
    change_permissions(scope, "roles:manage", fn resolved ->
      changeset =
        Role.changeset(%Role{account_id: scope.account.id, role_permissions: []}, attrs)

      with :ok <- guard_supplied_permissions_changeset(changeset, resolved),
           {:ok, role} <- Repo.insert(changeset) do
        audit_role(scope, "role.created", role)
      end
    end)
  end

  @doc """
  Updates a role's name, description and, when `attrs` has `permissions`, its
  whole permission set. Needs `roles:manage`; the caller must cover the role
  as it is and as it would become. Owner is `:locked`.

  Every update increments `lock_version`. `opts[:lock_version]` is the version
  the editor opened; a mismatch is `:stale`.
  """
  @spec update_role(Scope.t(), String.t(), map(), keyword()) ::
          {:ok, Role.t()}
          | {:error, Ecto.Changeset.t() | :unauthorized | :not_found | :locked | :stale}
  def update_role(scope, id, attrs, opts \\ []) do
    change_permissions(scope, "roles:manage", fn resolved ->
      with {:ok, role} <- lock_role(scope, id),
           :ok <- guard_unlocked(role),
           :ok <- guard_version(role, Keyword.get(opts, :lock_version)),
           :ok <- guard_role(resolved, role),
           {:ok, role} <- persist_role_update(role, attrs, resolved) do
        audit_role(scope, "role.updated", role)
      end
    end)
  end

  defp persist_role_update(role, attrs, resolved) do
    changeset =
      role
      |> Role.changeset(attrs)
      |> Ecto.Changeset.put_change(:lock_version, role.lock_version + 1)

    permissions_supplied? =
      Map.has_key?(attrs, "permissions") or Map.has_key?(attrs, :permissions)

    with :ok <- guard_role_update(changeset, resolved, permissions_supplied?) do
      changeset
      |> maybe_preserve_masked_permissions(role, resolved, permissions_supplied?)
      |> Repo.update()
    end
  end

  defp maybe_preserve_masked_permissions(changeset, _role, _resolved, false), do: changeset

  defp maybe_preserve_masked_permissions(changeset, role, resolved, true) do
    catalog = Catalog.names()

    masked_names =
      role
      |> Role.permission_names()
      |> Enum.filter(fn name ->
        MapSet.member?(catalog, name) and not MapSet.member?(resolved.allowed_permissions, name)
      end)

    case masked_names do
      [] ->
        changeset

      masked ->
        requested_names = changeset |> Ecto.Changeset.apply_changes() |> Role.permission_names()
        existing = Map.new(role.role_permissions, &{&1.permission, &1})

        rows =
          for name <- Enum.uniq(requested_names ++ masked) do
            existing
            |> Map.get(name, %RolePermission{})
            |> RolePermission.changeset(%{permission: name})
          end

        Ecto.Changeset.put_assoc(changeset, :role_permissions, rows)
    end
  end

  @doc """
  Deletes a role. Needs `roles:manage` and coverage of the role. Owner is
  `:locked`; a role any member holds is `:in_use`.
  """
  @spec delete_role(Scope.t(), String.t()) ::
          {:ok, Role.t()} | {:error, :unauthorized | :not_found | :locked | :in_use}
  def delete_role(scope, id) do
    change_permissions(scope, "roles:manage", fn resolved ->
      with {:ok, role} <- lock_role(scope, id),
           :ok <- guard_unlocked(role),
           :ok <- guard_role(resolved, role),
           :ok <- guard_unheld(role),
           {:ok, role} <- Repo.delete(role) do
        audit_role(scope, "role.deleted", role)
      end
    end)
  end

  defp audit_role(scope, action, %Role{} = role) do
    permissions =
      case role.role_permissions do
        list when is_list(list) -> list |> Enum.map(& &1.permission) |> Enum.sort()
        _not_loaded -> nil
      end

    :ok =
      Audit.log(scope, action, {"role", role.id},
        metadata: %{"name" => role.name, "permissions" => permissions}
      )

    {:ok, role}
  end

  defp lock_role(%Scope{account: %Account{id: account_id}}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Role{} = role <-
           Repo.one(
             from r in Role,
               where: r.id == ^id and r.account_id == ^account_id,
               lock: "FOR UPDATE",
               preload: :role_permissions
           ) do
      {:ok, role}
    else
      _ -> {:error, :not_found}
    end
  end

  defp guard_unlocked(role), do: if(Role.owner?(role), do: {:error, :locked}, else: :ok)

  defp guard_version(_role, nil), do: :ok
  defp guard_version(%Role{lock_version: version}, version), do: :ok
  defp guard_version(_role, _version), do: {:error, :stale}

  defp guard_role(resolved, role),
    do: if(covers_role?(resolved, role), do: :ok, else: {:error, :unauthorized})

  defp guard_unheld(role) do
    if Repo.exists?(from aur in AccountUserRole, where: aur.role_id == ^role.id),
      do: {:error, :in_use},
      else: :ok
  end

  defp guard_role_update(%Ecto.Changeset{valid?: false} = changeset, _resolved, _supplied?),
    do: {:error, changeset}

  defp guard_role_update(changeset, resolved, true),
    do: guard_supplied_permissions_changeset(changeset, resolved)

  defp guard_role_update(changeset, resolved, false) do
    if covers_role?(resolved, Ecto.Changeset.apply_changes(changeset)),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp guard_supplied_permissions_changeset(
         %Ecto.Changeset{valid?: false} = changeset,
         _resolved
       ),
       do: {:error, changeset}

  defp guard_supplied_permissions_changeset(changeset, resolved) do
    applied = Ecto.Changeset.apply_changes(changeset)
    catalog = Catalog.names()

    allowed? =
      applied
      |> Role.permission_names()
      |> Enum.filter(&MapSet.member?(catalog, &1))
      |> Enum.all?(&MapSet.member?(resolved.permissions, &1))

    if allowed?, do: :ok, else: {:error, :unauthorized}
  end

  ## Role assignment

  @doc """
  Replaces a member's roles with `role_ids`, the complete new set. Needs
  `members:assign_roles`; the caller must cover every role added or removed,
  and only an owner changes a member who holds Owner. Removing Owner from the
  only holder is `:last_owner`. Returns the member with `:user` and `:roles`
  loaded. A member or role of another account, or a malformed id, is
  `:not_found`.
  """
  @spec set_member_roles(Scope.t(), String.t(), [String.t()]) ::
          {:ok, AccountUser.t()}
          | {:error, :unauthorized | :not_found | :last_owner | :locked_member}
  def set_member_roles(scope, account_user_id, role_ids) do
    change_permissions(scope, "members:assign_roles", fn resolved ->
      with {:ok, target} <- lock_member(scope, account_user_id),
           {:ok, requested} <- fetch_roles(scope.account.id, role_ids),
           {added, removed} = role_changes(target, requested),
           :ok <- guard_owner_target(resolved, target),
           :ok <- guard_roles(resolved, added ++ removed),
           :ok <- guard_locked_owner_assignment(target, added),
           :ok <- guard_owner_removal(scope.account.id, target, removed) do
        replace_assignments(target, added, removed)
        notify_roles_changed(scope, target, requested, added ++ removed)

        :ok = audit_roles_changed(scope, target, added, removed)

        {:ok,
         Repo.preload(
           target,
           [:user, roles: from(r in Role, order_by: fragment("lower(?)", r.name))],
           force: true
         )}
      end
    end)
  end

  @doc """
  Locks a member of the scope's account `FOR UPDATE`, with `roles` and their
  permissions loaded. For use inside `change_permissions/3`. A member of
  another account or a malformed id is `:not_found`.
  """
  @spec lock_member(Scope.t(), String.t()) :: {:ok, AccountUser.t()} | {:error, :not_found}
  def lock_member(%Scope{account: %Account{id: account_id}}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %AccountUser{} = member <-
           Repo.one(
             from au in AccountUser,
               where: au.id == ^id and au.account_id == ^account_id,
               lock: "FOR UPDATE",
               preload: [roles: :role_permissions]
           ) do
      {:ok, member}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Fetches the account's roles for `role_ids`, locked `FOR SHARE` with their
  permissions, and checks the caller may give each out (see `covers_role?/2`).
  For use inside `change_permissions/3`. A role of another account or a
  malformed id is `:not_found`; an uncovered role is `:unauthorized`.
  """
  @spec fetch_assignable_roles(resolved(), Ecto.UUID.t(), [String.t()]) ::
          {:ok, [Role.t()]} | {:error, :not_found | :unauthorized}
  def fetch_assignable_roles(resolved, account_id, role_ids) do
    with {:ok, roles} <- fetch_roles(account_id, role_ids),
         :ok <- guard_roles(resolved, roles) do
      {:ok, roles}
    end
  end

  # Locked in the same transaction as the assignment so they cannot be deleted meanwhile.
  defp fetch_roles(account_id, role_ids) when is_list(role_ids) do
    with {:ok, ids} <- cast_ids(Enum.uniq(role_ids)) do
      roles =
        Repo.all(
          from r in Role,
            where: r.account_id == ^account_id and r.id in ^ids,
            lock: "FOR SHARE",
            preload: :role_permissions
        )

      if length(roles) == length(ids), do: {:ok, roles}, else: {:error, :not_found}
    end
  end

  defp fetch_roles(_account_id, _role_ids), do: {:error, :not_found}

  defp cast_ids(ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case Ecto.UUID.cast(id) do
        {:ok, uuid} -> {:cont, {:ok, [uuid | acc]}}
        :error -> {:halt, {:error, :not_found}}
      end
    end)
  end

  defp role_changes(target, requested) do
    current_ids = MapSet.new(target.roles, & &1.id)
    requested_ids = MapSet.new(requested, & &1.id)

    {Enum.reject(requested, &MapSet.member?(current_ids, &1.id)),
     Enum.reject(target.roles, &MapSet.member?(requested_ids, &1.id))}
  end

  defp guard_owner_target(resolved, target) do
    if Enum.any?(target.roles, &Role.owner?/1) and not resolved.owner?,
      do: {:error, :unauthorized},
      else: :ok
  end

  defp guard_roles(resolved, roles) do
    if Enum.all?(roles, &covers_role?(resolved, &1)), do: :ok, else: {:error, :unauthorized}
  end

  defp guard_locked_owner_assignment(%AccountUser{locked_at: nil}, _added), do: :ok

  defp guard_locked_owner_assignment(_target, added) do
    if Enum.any?(added, &Role.owner?/1), do: {:error, :locked_member}, else: :ok
  end

  defp guard_owner_removal(account_id, target, removed) do
    if Enum.any?(removed, &Role.owner?/1),
      do: guard_last_owner(account_id, target.id),
      else: :ok
  end

  defp audit_roles_changed(_scope, _target, [], []), do: :ok

  defp audit_roles_changed(scope, target, added, removed) do
    Audit.log(scope, "member.roles_changed", {"account_user", target.id},
      metadata: %{
        "user_id" => target.user_id,
        "added_role_ids" => Enum.map(added, & &1.id),
        "removed_role_ids" => Enum.map(removed, & &1.id)
      }
    )
  end

  defp notify_roles_changed(_scope, _target, _requested, []), do: :ok

  defp notify_roles_changed(scope, target, requested, _changed) do
    names = requested |> Enum.map(& &1.name) |> Enum.sort_by(&String.downcase/1)

    {:ok, _} =
      GoodBase.Notifications.notify(scope.account.id, "members:roles_changed", [target.user_id],
        subject: {"account_user", target.id},
        params: %{"roles" => names},
        actor_user_id: scope.user.id
      )

    :ok
  end

  defp replace_assignments(target, added, removed) do
    removed_ids = Enum.map(removed, & &1.id)

    Repo.delete_all(
      from aur in AccountUserRole,
        where: aur.account_user_id == ^target.id and aur.role_id in ^removed_ids
    )

    now = DateTime.utc_now(:second)

    rows =
      for role <- added do
        %{
          id: Ecto.UUID.generate(),
          account_id: target.account_id,
          account_user_id: target.id,
          role_id: role.id,
          inserted_at: now
        }
      end

    Repo.insert_all(AccountUserRole, rows)
  end

  @doc """
  Whether `resolved` covers every role the target holds, so its holder may
  change or remove the member. `{:error, :unauthorized}` otherwise.
  """
  @spec guard_member_change(resolved(), AccountUser.t()) :: :ok | {:error, :unauthorized}
  def guard_member_change(resolved, %AccountUser{} = target) do
    roles = Repo.preload(target, [roles: :role_permissions], force: true).roles
    guard_roles(resolved, roles)
  end

  @doc """
  `{:error, :last_owner}` when the member is the only holder of the account's
  Owner role, so it cannot lose or leave it; `:ok` otherwise. Call it inside
  a `change_permissions/3` transaction.
  """
  @spec guard_last_owner(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok | {:error, :last_owner}
  def guard_last_owner(account_id, leaving_account_user_id) do
    holders =
      Repo.all(
        from aur in AccountUserRole,
          join: r in Role,
          on: r.id == aur.role_id,
          where: r.account_id == ^account_id and r.template_key == "owner",
          select: aur.account_user_id
      )

    if holders == [leaving_account_user_id], do: {:error, :last_owner}, else: :ok
  end

  @doc """
  Adds the permissions to every account's role seeded from the template
  `template_key`, skipping grants already held and bumping `lock_version` on
  the roles that gained one. For a user app that adds a
  permission to a default role after accounts exist. Raises `ArgumentError`
  for a name outside the catalog or for `"owner"`, which holds everything.
  """
  @spec grant_to_template_roles(String.t() | atom(), [String.t()]) :: :ok
  def grant_to_template_roles(key, permissions) when is_atom(key),
    do: grant_to_template_roles(to_string(key), permissions)

  def grant_to_template_roles("owner", _permissions),
    do: raise(ArgumentError, "the owner role holds the whole catalog and takes no grants")

  def grant_to_template_roles(template_key, permissions) do
    Enum.each(permissions, &Catalog.fetch!/1)
    role_ids = Repo.all(from r in Role, where: r.template_key == ^template_key, select: r.id)
    now = DateTime.utc_now(:second)

    rows =
      for role_id <- role_ids, permission <- Enum.uniq(permissions) do
        %{
          id: Ecto.UUID.generate(),
          role_id: role_id,
          permission: permission,
          inserted_at: now,
          updated_at: now
        }
      end

    granted =
      for chunk <- Enum.chunk_every(rows, 1000),
          row <-
            elem(
              Repo.insert_all(RolePermission, chunk,
                on_conflict: :nothing,
                returning: [:role_id]
              ),
              1
            ),
          uniq: true,
          do: row.role_id

    # An editor opened before the grant must get :stale rather than drop it.
    Repo.update_all(from(r in Role, where: r.id in ^granted), inc: [lock_version: 1])

    :ok
  end
end
