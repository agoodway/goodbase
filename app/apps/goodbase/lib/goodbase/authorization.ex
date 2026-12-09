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
  ended or expired; ending a row locks only that row. A
  `permission_transaction/3` function must not update the account row or call
  `change_permissions/3` (it holds the share lock and would wait on itself or
  on a concurrent change); changes to the account row itself go through
  `change_permissions/3`.

  ## Broadcasts

  `change_permissions/3` broadcasts `{:permissions_changed, account_id}` on
  `permissions_topic/1` once its own transaction has committed, so open pages
  can refresh. Call it outside an outer transaction: inside one the broadcast
  goes out before the outer commit and subscribers would read the old state.
  """

  import Ecto.Query, warn: false

  require Logger

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Audit
  alias GoodBase.Authorization.{AccountUserRole, Catalog, Role, RolePermission}
  alias GoodBase.Repo

  @type resolved :: %{
          account_user: AccountUser.t(),
          owner?: boolean(),
          permissions: MapSet.t(String.t())
        }

  @seeds [
    {"owner", "Owner", "Full access to the account"},
    {"admin", "Admin", "Manages users and roles"},
    {"member", "Member", "Standard access"}
  ]

  ## Seeding

  @doc """
  Creates the account's Owner, Admin and Member roles, in that order. Owner
  has no grants because holding it grants the whole catalog; Admin and Member
  get the catalog's default permissions.

  Call inside a transaction when the roles must be created atomically with
  the account.
  """
  @spec seed_roles(Account.t()) :: {:ok, [Role.t()]} | {:error, Ecto.Changeset.t()}
  def seed_roles(%Account{} = account) do
    Enum.reduce_while(@seeds, {:ok, []}, fn {key, name, description}, {:ok, acc} ->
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
    %Role{account_id: account.id, template_key: key, role_permissions: []}
    |> Role.changeset(%{name: name, description: description, permissions: template(key)})
    |> Repo.insert()
  end

  defp template("owner"), do: []
  defp template("admin"), do: Catalog.template(:admin)
  defp template("member"), do: Catalog.template(:member)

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

  ## Resolving

  @doc """
  Works out what the user holds in the account, from the database.

  Holding Owner gives `owner?: true` and the whole catalog. Otherwise the
  permissions are the union of the roles' grants, limited to the current
  catalog. A user who is not a member is unauthorized.
  """
  @spec resolve(User.t(), Account.t()) :: {:ok, resolved()} | {:error, :unauthorized}
  def resolve(%User{} = user, %Account{} = account) do
    case Repo.get_by(AccountUser, user_id: user.id, account_id: account.id) do
      nil -> {:error, :unauthorized}
      %AccountUser{} = account_user -> {:ok, build_resolved(account_user)}
    end
  end

  defp build_resolved(account_user) do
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
      %{account_user: account_user, owner?: true, permissions: Catalog.names()}
    else
      granted =
        for {_key, permission} <- rows, permission != nil, into: MapSet.new(), do: permission

      %{
        account_user: account_user,
        owner?: false,
        permissions: MapSet.intersection(granted, Catalog.names())
      }
    end
  end

  @doc """
  The subset of `user_ids` who are members of `account_id` and, when
  `permission` is not nil, hold it (an Owner holder always does). One query.
  Raises `ArgumentError` for a permission outside the catalog.
  """
  @spec member_user_ids(String.t(), [String.t()], String.t() | nil) :: MapSet.t(String.t())
  def member_user_ids(_account_id, [], _permission), do: MapSet.new()

  def member_user_ids(account_id, user_ids, nil) do
    from(au in AccountUser,
      where: au.account_id == ^account_id and au.user_id in ^user_ids,
      select: au.user_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  def member_user_ids(account_id, user_ids, permission) do
    Catalog.fetch!(permission)

    from(au in AccountUser,
      join: aur in AccountUserRole,
      on: aur.account_user_id == au.id,
      join: r in Role,
      on: r.id == aur.role_id,
      left_join: rp in RolePermission,
      on: rp.role_id == r.id and rp.permission == ^permission,
      where: au.account_id == ^account_id and au.user_id in ^user_ids,
      where: r.template_key == "owner" or not is_nil(rp.id),
      distinct: true,
      select: au.user_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Fills the scope's account, membership and permissions for the account.
  """
  @spec load_scope(Scope.t(), Account.t()) :: {:ok, Scope.t()} | {:error, :unauthorized}
  def load_scope(%Scope{user: %User{} = user} = scope, %Account{} = account) do
    with {:ok, resolved} <- resolve(user, account) do
      {:ok,
       %{
         scope
         | account: account,
           account_user: resolved.account_user,
           permissions: resolved.permissions,
           owner?: resolved.owner?
       }}
    end
  end

  def load_scope(%Scope{}, %Account{}), do: {:error, :unauthorized}

  ## Checks

  @doc """
  Whether the scope holds the permission, read from the scope as loaded.
  Raises `ArgumentError` for a name outside the catalog.

  False for `nil` and for a scope without an account. This can be stale; use
  `authorize/2` before acting.
  """
  @spec can?(Scope.t() | nil, String.t()) :: boolean()
  def can?(scope, permission) do
    Catalog.fetch!(permission)

    case scope do
      %Scope{account: %Account{}, permissions: permissions} ->
        MapSet.member?(permissions, permission)

      _ ->
        false
    end
  end

  @doc """
  Re-resolves the scope's user in its account from the database and checks the
  permission. Raises `ArgumentError` for a name outside the catalog.
  """
  @spec authorize(Scope.t() | nil, String.t()) :: {:ok, resolved()} | {:error, :unauthorized}
  def authorize(scope, permission) do
    Catalog.fetch!(permission)

    with %Scope{user: %User{} = user, account: %Account{} = account} <- scope,
         {:ok, resolved} <- resolve(user, account),
         true <- MapSet.member?(resolved.permissions, permission) do
      {:ok, resolved}
    else
      _ -> {:error, :unauthorized}
    end
  end

  @doc """
  Whether the holder may give out the role: for Owner only an owner, otherwise
  every permission the role grants is held. Grants of permissions that have
  left the catalog are ignored: resolution never yields them, so no caller
  could cover them. The role's `role_permissions` must be loaded.
  """
  @spec covers_role?(resolved() | Scope.t(), Role.t()) :: boolean()
  def covers_role?(%{owner?: owner?, permissions: permissions}, %Role{} = role) do
    if Role.owner?(role) do
      owner?
    else
      role |> catalog_grants() |> Enum.all?(&MapSet.member?(permissions, &1))
    end
  end

  defp catalog_grants(role) do
    names = Catalog.names()
    role |> Role.permission_names() |> Enum.filter(&MapSet.member?(names, &1))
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
          preload: [roles: :role_permissions]
        )
        |> Repo.all()
        |> Enum.filter(&covers_member?(resolved, &1))
        |> MapSet.new(& &1.user_id)

      {:error, :forbidden} ->
        MapSet.new()
    end
  end

  defp impersonator_authority(%Scope{impersonator: nil, account: %Account{}} = scope) do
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
    Catalog.fetch!(permission)
    guarded_transaction(scope, permission, :share, fun)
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
    Catalog.fetch!(permission)
    outer? = Repo.in_transaction?()

    with {:ok, _} = result <- guarded_transaction(scope, permission, :change, fun) do
      if outer? do
        Logger.warning(
          "Permission change in account #{scope.account.id} broadcast inside an outer " <>
            "transaction, before it commits; call role and assignment changes outside transactions"
        )
      end

      broadcast_permissions_changed(scope.account.id)
      result
    end
  end

  defp guarded_transaction(scope, permission, lock_mode, fun) do
    Repo.transaction(fn ->
      with :ok <- lock_account(scope, lock_mode),
           :ok <- lock_impersonation(scope),
           {:ok, resolved} <- authorize(scope, permission),
           {:ok, value} <- fun.(resolved) do
        value
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp lock_account(%Scope{account: %Account{id: account_id}}, :share) do
    from(a in Account, where: a.id == ^account_id, lock: "FOR SHARE", select: a.id)
    |> Repo.one()
    |> locked()
  end

  defp lock_account(%Scope{account: %Account{id: account_id}}, :change) do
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

  @doc "The PubSub topic permission changes in `account_id` are broadcast on."
  @spec permissions_topic(String.t()) :: String.t()
  def permissions_topic(account_id), do: "account:#{account_id}:permissions"

  @doc "Subscribes the calling process to permission changes in `account_id`."
  @spec subscribe(String.t()) :: :ok
  def subscribe(account_id) do
    :ok = Phoenix.PubSub.subscribe(GoodBase.PubSub, permissions_topic(account_id))
  end

  defp broadcast_permissions_changed(account_id) do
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

      with :ok <- guard_changeset(changeset, resolved),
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

    with :ok <- guard_changeset(changeset, resolved), do: Repo.update(changeset)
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

  # An invalid changeset is returned for the form; a valid one must grant only
  # permissions the caller holds.
  defp guard_changeset(%Ecto.Changeset{valid?: false} = changeset, _resolved),
    do: {:error, changeset}

  defp guard_changeset(changeset, resolved) do
    if covers_role?(resolved, Ecto.Changeset.apply_changes(changeset)),
      do: :ok,
      else: {:error, :unauthorized}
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
          {:ok, AccountUser.t()} | {:error, :unauthorized | :not_found | :last_owner}
  def set_member_roles(scope, account_user_id, role_ids) do
    change_permissions(scope, "members:assign_roles", fn resolved ->
      with {:ok, target} <- lock_member(scope, account_user_id),
           {:ok, requested} <- fetch_roles(scope.account.id, role_ids),
           {added, removed} = role_changes(target, requested),
           :ok <- guard_owner_target(resolved, target),
           :ok <- guard_roles(resolved, added ++ removed),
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
  @spec grant_to_template_roles(String.t(), [String.t()]) :: :ok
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
