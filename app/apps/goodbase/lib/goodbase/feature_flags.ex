defmodule GoodBase.FeatureFlags do
  @moduledoc """
  Feature flags stored in the database.

  A flag supports global on/off state, deterministic percentage rollouts
  (`:accounts`, `:users`, or `:time`), extensible group rules
  (`GoodBase.FeatureFlags.GroupCatalog`), per-account tri-state overrides, and
  per-user tri-state overrides. Code checks a flag by name, passing the scope,
  account, or user when it has one:

      if GoodBase.FeatureFlags.enabled?(:new_checkout, scope), do: ...

  Use `evaluate/2` when you also need the winning rule reason. Evaluation
  precedence is strictly:

      User override > Account override > Group (deny-wins) > Global boolean > Percentage rollout > Default false

  A flag that does not exist is off, so code can ship its check before the flag
  is created.

  Superadmins manage flags at `/admin/feature-flags` and `/admin/accounts/:id`,
  or via `GoodBase.MCP.AdminTools.FeatureFlags`. Scoped write functions
  re-verify non-impersonating superadmin status against Postgres and record a
  `GoodBase.Audit` entry in the same transaction. Checks are cached per flag
  name in `GoodBase.Cache` (TTL from `cache:feature_flags_ttl_seconds`, default
  5 minutes with ±10% jitter) and invalidated across nodes after every
  committed change.
  """
  import Ecto.Query

  require Logger

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.{Audit, Authorization, Cache, Repo, Settings}

  alias GoodBase.FeatureFlags.{
    Catalog,
    Definition,
    Flag,
    FlagAccount,
    FlagGroup,
    FlagUser,
    Group,
    GroupCatalog,
    Rollout,
    Telemetry
  }

  @error_backoff_ms 15_000

  @type target :: Scope.t() | Account.t() | User.t() | nil

  @type override_state :: :allow | :deny | :inherit

  @type catalog_status :: :configured | :past_sunset | :unconfigured | :unregistered

  @type catalog_entry :: %{
          name: String.t(),
          flag: Flag.t() | nil,
          definition: Definition.t() | nil,
          status: catalog_status()
        }

  @type reason ::
          :missing
          | {:user_override, boolean()}
          | {:account_override, boolean()}
          | {:group, String.t(), boolean()}
          | :global
          | Rollout.rollout_reason()
          | :default

  @type evaluation :: %{
          enabled?: boolean(),
          reason: reason()
        }

  @type account_override :: %{
          account: Account.t(),
          enabled: boolean(),
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type user_override :: %{
          user: User.t(),
          enabled: boolean(),
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type group_override :: %{
          group_key: String.t(),
          group: Group.t() | nil,
          enabled: boolean(),
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @doc """
  Whether the flag named `name` exists and is on, globally or for `target`.

  `target` is a `Scope`, an `Account`, a `User`, or `nil` (which checks the
  global state and `:time` rollouts only).
  """
  @spec enabled?(atom() | String.t(), target()) :: boolean()
  def enabled?(name, target \\ nil), do: evaluate(name, target).enabled?

  @doc """
  Evaluates the flag named `name` for `target`, returning `%{enabled?, reason}`.

  Evaluation order:

    1. Missing flag -> `%{enabled?: false, reason: :missing}`
    2. Explicit user override -> `%{enabled?: bool, reason: {:user_override, bool}}`
    3. Explicit account override -> `%{enabled?: bool, reason: {:account_override, bool}}`
    4. Matching group rules (sorted by key; deny-wins) -> `%{enabled?: bool, reason: {:group, key, bool}}`
    5. Global enabled (`true`) -> `%{enabled?: true, reason: :global}`
    6. Percentage rollout (`:accounts`, `:users`, or `:time`) -> rollout reason
    7. Otherwise -> `%{enabled?: false, reason: :default}`
  """
  @spec evaluate(atom() | String.t(), target()) :: evaluation()
  def evaluate(name, target \\ nil)

  def evaluate(name, target) when is_atom(name),
    do: evaluate(Atom.to_string(name), target)

  def evaluate(name, target) when is_binary(name) do
    scope = normalize_target(target)
    evaluate_snapshot(name, fetch_flag(name), scope)
  end

  @doc """
  Evaluates the flag named `name` as `user` would see it in `account`, with
  the roles they hold there. Either may be `nil`. For operator tools: product
  code passes its scope to `evaluate/2`.
  """
  @spec evaluate_for(String.t(), Account.t() | nil, User.t() | nil) :: evaluation()
  def evaluate_for(name, account, user) when is_binary(name) do
    if String.contains?(name, <<0>>),
      do: %{enabled?: false, reason: :missing},
      else: evaluate(name, scope_for(account, user))
  end

  defp scope_for(nil, nil), do: nil
  defp scope_for(%Account{} = account, nil), do: %Scope{account: account}
  defp scope_for(nil, %User{} = user), do: Scope.for_user(user)

  defp scope_for(%Account{} = account, %User{} = user) do
    case Authorization.load_scope(Scope.for_user(user), account) do
      {:ok, %Scope{} = scope} -> scope
      {:error, :unauthorized} -> %Scope{user: user, account: account}
    end
  end

  defp normalize_target(%Scope{} = scope), do: scope
  defp normalize_target(%Account{} = account), do: %Scope{account: account}
  defp normalize_target(%User{} = user), do: %Scope{user: user}
  defp normalize_target(_other), do: nil

  defp evaluate_snapshot(_name, :missing, _scope), do: %{enabled?: false, reason: :missing}

  defp evaluate_snapshot(name, snapshot, scope) do
    with :no_match <- match_user_override(snapshot, scope),
         :no_match <- match_account_override(snapshot, scope),
         :no_match <- match_group_override(snapshot, scope),
         :no_match <- match_global(snapshot),
         :no_match <- match_rollout(name, snapshot, scope) do
      %{enabled?: false, reason: :default}
    end
  end

  defp match_user_override(%{user_overrides: overrides}, %Scope{user: %User{id: id}}) do
    case Map.fetch(overrides, id) do
      {:ok, enabled} -> %{enabled?: enabled, reason: {:user_override, enabled}}
      :error -> :no_match
    end
  end

  defp match_user_override(_snapshot, _scope), do: :no_match

  defp match_account_override(%{account_overrides: overrides}, %Scope{account: %Account{id: id}}) do
    case Map.fetch(overrides, id) do
      {:ok, enabled} -> %{enabled?: enabled, reason: {:account_override, enabled}}
      :error -> :no_match
    end
  end

  defp match_account_override(_snapshot, _scope), do: :no_match

  defp match_group_override(%{group_overrides: overrides}, %Scope{} = scope)
       when map_size(overrides) > 0 do
    matching =
      overrides
      |> Enum.sort_by(fn {key, _enabled} -> key end)
      |> Enum.filter(fn {key, _enabled} -> GroupCatalog.member?(key, scope) end)

    case Enum.find(matching, fn {_key, enabled} -> enabled == false end) || List.first(matching) do
      {key, enabled} -> %{enabled?: enabled, reason: {:group, key, enabled}}
      nil -> :no_match
    end
  end

  defp match_group_override(_snapshot, _scope), do: :no_match

  defp match_global(%{enabled: true}), do: %{enabled?: true, reason: :global}
  defp match_global(_snapshot), do: :no_match

  defp match_rollout(
         name,
         %{rollout_type: type, rollout_basis_points: bp},
         scope
       ) do
    case Rollout.evaluate(name, type, bp, scope) do
      {:ok, enabled?, reason} -> %{enabled?: enabled?, reason: reason}
      :none -> :no_match
    end
  end

  @doc """
  Every flag, by name, with `account_count`, `account_allow_count`,
  `account_deny_count`, `user_count`, and `group_count` set.
  """
  @spec list_flags() :: [Flag.t()]
  def list_flags do
    account_counts =
      from fa in FlagAccount,
        group_by: fa.feature_flag_id,
        select: %{
          id: fa.feature_flag_id,
          total: count(),
          allow_count: filter(count(), fa.enabled == true),
          deny_count: filter(count(), fa.enabled == false)
        }

    user_counts =
      from fu in FlagUser,
        group_by: fu.feature_flag_id,
        select: %{id: fu.feature_flag_id, total: count()}

    group_counts =
      from fg in FlagGroup,
        group_by: fg.feature_flag_id,
        select: %{id: fg.feature_flag_id, total: count()}

    Repo.all(
      from f in Flag,
        left_join: ac in subquery(account_counts),
        on: ac.id == f.id,
        left_join: uc in subquery(user_counts),
        on: uc.id == f.id,
        left_join: gc in subquery(group_counts),
        on: gc.id == f.id,
        order_by: f.name,
        select_merge: %{
          account_count: coalesce(ac.total, 0),
          account_allow_count: coalesce(ac.allow_count, 0),
          account_deny_count: coalesce(ac.deny_count, 0),
          user_count: coalesce(uc.total, 0),
          group_count: coalesce(gc.total, 0)
        }
    )
  end

  @doc """
  The flag with id `id`. A malformed or unknown id is `{:error, :not_found}`.
  """
  @spec get_flag(term()) :: {:ok, Flag.t()} | {:error, :not_found}
  def get_flag(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Flag{} = flag <- Repo.get(Flag, uuid) do
      {:ok, flag}
    else
      _missing -> {:error, :not_found}
    end
  end

  @doc """
  The flag named `name` (atom or string). Unknown or invalid names return
  `{:error, :not_found}`.
  """
  @spec get_flag_by_name(term()) :: {:ok, Flag.t()} | {:error, :not_found}
  def get_flag_by_name(name) when is_atom(name) and not is_nil(name) do
    get_flag_by_name(Atom.to_string(name))
  end

  def get_flag_by_name(name) when is_binary(name) do
    trimmed = String.trim(name)

    if trimmed == "" or String.contains?(trimmed, <<0>>) do
      {:error, :not_found}
    else
      case Repo.get_by(Flag, name: trimmed) do
        %Flag{} = flag -> {:ok, flag}
        nil -> {:error, :not_found}
      end
    end
  end

  def get_flag_by_name(_other), do: {:error, :not_found}

  @doc """
  Resolves a flag by either `:id` (UUID) or `:name` from a map/keyword reference.
  """
  @spec get_flag_by_ref(map()) :: {:ok, Flag.t()} | {:error, :not_found | :missing_identifier}
  def get_flag_by_ref(%{id: id}) when is_binary(id) and id != "", do: get_flag(id)

  def get_flag_by_ref(%{name: name}) when is_binary(name) and name != "",
    do: get_flag_by_name(name)

  def get_flag_by_ref(_other), do: {:error, :missing_identifier}

  @doc "A changeset for a new flag form."
  @spec change_flag(map()) :: Ecto.Changeset.t()
  def change_flag(attrs \\ %{}), do: Flag.create_changeset(%Flag{}, attrs)

  @doc "A changeset for editing an existing flag's description."
  @spec change_flag_update(Flag.t(), map()) :: Ecto.Changeset.t()
  def change_flag_update(%Flag{} = flag, attrs \\ %{}), do: Flag.update_changeset(flag, attrs)

  @doc "A changeset for editing an existing flag's percentage rollout."
  @spec change_flag_rollout(Flag.t(), map()) :: Ecto.Changeset.t()
  def change_flag_rollout(%Flag{} = flag, attrs \\ %{}), do: Flag.rollout_changeset(flag, attrs)

  @doc """
  Creates a flag from `:name`, `:description` and `:enabled` (off when not
  given).
  """
  @spec create_flag(map()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def create_flag(attrs), do: do_create_flag(nil, attrs)

  @doc """
  Superadmin-guarded and audited variant of `create_flag/1`.
  """
  @spec create_flag(Scope.t() | nil, map()) ::
          {:ok, Flag.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def create_flag(scope, attrs) do
    with :ok <- guard_superadmin(scope) do
      do_create_flag(scope, attrs)
    end
  end

  defp do_create_flag(scope, attrs) do
    result =
      Repo.transact(fn ->
        with {:ok, flag} <- attrs |> change_flag() |> Repo.insert() do
          maybe_audit(scope, "feature_flag.created", flag, %{
            "name" => flag.name,
            "enabled" => flag.enabled
          })

          {:ok, flag}
        end
      end)

    with {:ok, flag} <- result do
      after_mutation(:created, flag)
      {:ok, flag}
    end
  end

  @doc """
  Updates `flag`'s editable metadata (`:description`). The flag's name cannot
  be changed. A flag deleted meanwhile is an `:id` error.
  """
  @spec update_flag(Flag.t(), map()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def update_flag(%Flag{} = flag, attrs), do: do_update_flag(nil, flag, attrs)

  @doc """
  Superadmin-guarded and audited variant of `update_flag/2`.
  """
  @spec update_flag(Scope.t() | nil, Flag.t(), map()) ::
          {:ok, Flag.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def update_flag(scope, %Flag{} = flag, attrs) do
    with :ok <- guard_superadmin(scope) do
      do_update_flag(scope, flag, attrs)
    end
  end

  defp do_update_flag(scope, flag, attrs) do
    result =
      Repo.transact(fn ->
        with {:ok, updated} <-
               flag |> Flag.update_changeset(attrs) |> Repo.update(stale_error_field: :id) do
          maybe_audit(scope, "feature_flag.updated", updated, %{"name" => updated.name})
          {:ok, updated}
        end
      end)

    with {:ok, updated} <- result do
      after_mutation(:updated, updated)
      {:ok, updated}
    end
  end

  @doc """
  Switches `flag` on or off for everyone. Its overrides and rollout config are
  kept. A flag deleted meanwhile is an `:id` error.
  """
  @spec set_enabled(Flag.t(), boolean()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def set_enabled(%Flag{} = flag, enabled) when is_boolean(enabled),
    do: do_set_enabled(nil, flag, enabled)

  @doc """
  Superadmin-guarded and audited variant of `set_enabled/2`.
  """
  @spec set_enabled(Scope.t() | nil, Flag.t(), boolean()) ::
          {:ok, Flag.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def set_enabled(scope, %Flag{} = flag, enabled) when is_boolean(enabled) do
    with :ok <- guard_superadmin(scope) do
      do_set_enabled(scope, flag, enabled)
    end
  end

  defp do_set_enabled(scope, flag, enabled) do
    result =
      Repo.transact(fn ->
        with {:ok, updated} <-
               flag
               |> Ecto.Changeset.change(enabled: enabled)
               |> Repo.update(stale_error_field: :id) do
          maybe_audit(scope, "feature_flag.toggled", updated, %{
            "name" => updated.name,
            "enabled" => enabled
          })

          {:ok, updated}
        end
      end)

    with {:ok, updated} <- result do
      after_mutation(:toggled, updated)
      {:ok, updated}
    end
  end

  @doc """
  Configures `flag`'s percentage rollout (`:none | :accounts | :users | :time`)
  and `basis_points` (`1..9999`, or `nil` when `:none`).
  """
  @spec set_rollout(Flag.t(), Rollout.rollout_type(), integer() | nil) ::
          {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def set_rollout(%Flag{} = flag, rollout_type, basis_points),
    do: do_set_rollout(nil, flag, rollout_type, basis_points)

  @doc """
  Superadmin-guarded and audited variant of `set_rollout/3`.
  """
  @spec set_rollout(Scope.t() | nil, Flag.t(), Rollout.rollout_type(), integer() | nil) ::
          {:ok, Flag.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def set_rollout(scope, %Flag{} = flag, rollout_type, basis_points) do
    with :ok <- guard_superadmin(scope) do
      do_set_rollout(scope, flag, rollout_type, basis_points)
    end
  end

  defp do_set_rollout(scope, flag, rollout_type, basis_points) do
    attrs = %{rollout_type: rollout_type, rollout_basis_points: basis_points}

    result =
      Repo.transact(fn ->
        with {:ok, updated} <-
               flag |> Flag.rollout_changeset(attrs) |> Repo.update(stale_error_field: :id) do
          maybe_audit(scope, "feature_flag.rollout_updated", updated, %{
            "name" => updated.name,
            "rollout_type" => Atom.to_string(updated.rollout_type),
            "rollout_basis_points" => updated.rollout_basis_points
          })

          {:ok, updated}
        end
      end)

    with {:ok, updated} <- result do
      after_mutation(:rollout_updated, updated)
      {:ok, updated}
    end
  end

  @doc "Clears `flag`'s percentage rollout (sets `rollout_type: :none`)."
  @spec clear_rollout(Flag.t()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def clear_rollout(%Flag{} = flag), do: set_rollout(flag, :none, nil)

  @doc "Superadmin-guarded and audited variant of `clear_rollout/1`."
  @spec clear_rollout(Scope.t() | nil, Flag.t()) ::
          {:ok, Flag.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def clear_rollout(scope, %Flag{} = flag), do: set_rollout(scope, flag, :none, nil)

  @doc """
  Deletes `flag` and all of its overrides. Checks of its name answer `false`
  from then on. A flag deleted meanwhile is an `:id` error.
  """
  @spec delete_flag(Flag.t()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def delete_flag(%Flag{} = flag), do: do_delete_flag(nil, flag)

  @doc """
  Superadmin-guarded and audited variant of `delete_flag/1`.
  """
  @spec delete_flag(Scope.t() | nil, Flag.t()) ::
          {:ok, Flag.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def delete_flag(scope, %Flag{} = flag) do
    with :ok <- guard_superadmin(scope) do
      do_delete_flag(scope, flag)
    end
  end

  defp do_delete_flag(scope, flag) do
    result =
      Repo.transact(fn ->
        with {:ok, deleted} <- Repo.delete(flag, stale_error_field: :id) do
          maybe_audit(scope, "feature_flag.deleted", deleted, %{"name" => deleted.name})
          {:ok, deleted}
        end
      end)

    with {:ok, deleted} <- result do
      after_mutation(:deleted, deleted)
      {:ok, deleted}
    end
  end

  @doc """
  Lists every feature flag in name order alongside `account_id`'s override state
  (`:allow | :deny | :inherit`), effective boolean, and evaluation reason
  (including group rules matching the account and `:accounts` rollouts).
  """
  @spec list_flags_for_account(Ecto.UUID.t()) :: [
          %{
            flag: Flag.t(),
            override: override_state(),
            listed?: boolean(),
            effective?: boolean(),
            reason: reason()
          }
        ]
  def list_flags_for_account(account_id) when is_binary(account_id) do
    account =
      case Ecto.UUID.cast(account_id) do
        {:ok, uuid} -> Repo.get(Account, uuid)
        :error -> nil
      end

    scope =
      if account, do: %Scope{account: account}, else: %Scope{account: %Account{id: account_id}}

    group_rows_by_flag =
      Repo.all(from fg in FlagGroup, select: {fg.feature_flag_id, fg.group_key, fg.enabled})
      |> Enum.group_by(&elem(&1, 0), fn {_flag_id, key, enabled} -> {key, enabled} end)

    Repo.all(
      from f in Flag,
        left_join: fa in FlagAccount,
        on: fa.feature_flag_id == f.id and fa.account_id == ^account_id,
        order_by: f.name,
        select: %{flag: f, override_enabled: fa.enabled}
    )
    |> Enum.map(fn %{flag: flag, override_enabled: override_enabled} ->
      {override, account_overrides} =
        case override_enabled do
          true -> {:allow, %{account_id => true}}
          false -> {:deny, %{account_id => false}}
          nil -> {:inherit, %{}}
        end

      group_overrides = group_rows_by_flag |> Map.get(flag.id, []) |> Map.new()

      snapshot = %{
        enabled: flag.enabled,
        rollout_type: flag.rollout_type,
        rollout_basis_points: flag.rollout_basis_points,
        user_overrides: %{},
        account_overrides: account_overrides,
        group_overrides: group_overrides
      }

      %{enabled?: effective?, reason: reason} = evaluate_snapshot(flag.name, snapshot, scope)

      %{
        flag: flag,
        override: override,
        listed?: override == :allow,
        effective?: effective?,
        reason: reason
      }
    end)
  end

  @doc "The accounts `flag` is explicitly forced on for, by name."
  @spec list_flag_accounts(Flag.t()) :: [Account.t()]
  def list_flag_accounts(%Flag{id: flag_id}) do
    Repo.all(
      from a in Account,
        join: fa in FlagAccount,
        on: fa.account_id == a.id,
        where: fa.feature_flag_id == ^flag_id and fa.enabled == true,
        order_by: [a.name, a.id]
    )
  end

  @doc "Every per-account override (allow and deny) on `flag`, ordered by account name."
  @spec list_flag_account_overrides(Flag.t()) :: [account_override()]
  def list_flag_account_overrides(%Flag{id: flag_id}) do
    Repo.all(
      from a in Account,
        join: fa in FlagAccount,
        on: fa.account_id == a.id,
        where: fa.feature_flag_id == ^flag_id,
        order_by: [a.name, a.id],
        select: %{
          account: a,
          enabled: fa.enabled,
          inserted_at: fa.inserted_at,
          updated_at: fa.updated_at
        }
    )
  end

  @doc "Every per-user override (allow and deny) on `flag`, ordered by user email."
  @spec list_flag_user_overrides(Flag.t()) :: [user_override()]
  def list_flag_user_overrides(%Flag{id: flag_id}) do
    Repo.all(
      from u in User,
        join: fu in FlagUser,
        on: fu.user_id == u.id,
        where: fu.feature_flag_id == ^flag_id,
        order_by: [u.email, u.id],
        select: %{
          user: u,
          enabled: fu.enabled,
          inserted_at: fu.inserted_at,
          updated_at: fu.updated_at
        }
    )
  end

  @doc "Every group override on `flag`, ordered by `group_key`, annotated with its catalog `Group` (or `nil` if orphaned)."
  @spec list_flag_group_overrides(Flag.t()) :: [group_override()]
  def list_flag_group_overrides(%Flag{id: flag_id}) do
    groups_by_key = Map.new(GroupCatalog.list(), &{&1.key, &1})

    Repo.all(
      from fg in FlagGroup,
        where: fg.feature_flag_id == ^flag_id,
        order_by: fg.group_key,
        select: %{
          group_key: fg.group_key,
          enabled: fg.enabled,
          inserted_at: fg.inserted_at,
          updated_at: fg.updated_at
        }
    )
    |> Enum.map(fn row ->
      Map.put(row, :group, Map.get(groups_by_key, row.group_key))
    end)
  end

  @doc """
  Sets a per-account override on `flag` (`enabled: true` forces on; `false`
  forces off). Upserts cleanly if an override already exists. A flag deleted
  meanwhile is a `:feature_flag` error.
  """
  @spec set_account_override(Flag.t(), Account.t(), boolean()) ::
          {:ok, Account.t()} | {:error, Ecto.Changeset.t()}
  def set_account_override(%Flag{} = flag, %Account{} = account, enabled)
      when is_boolean(enabled) do
    do_set_account_override(nil, flag, account, enabled)
  end

  @doc """
  Superadmin-guarded and audited variant of `set_account_override/3`.
  """
  @spec set_account_override(Scope.t() | nil, Flag.t(), Account.t(), boolean()) ::
          {:ok, Account.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def set_account_override(scope, %Flag{} = flag, %Account{} = account, enabled)
      when is_boolean(enabled) do
    with :ok <- guard_superadmin(scope) do
      do_set_account_override(scope, flag, account, enabled)
    end
  end

  defp do_set_account_override(scope, flag, account, enabled) do
    now = DateTime.utc_now(:second)

    result =
      Repo.transact(fn ->
        flag
        |> FlagAccount.changeset(account, enabled)
        |> Repo.insert(
          on_conflict: [set: [enabled: enabled, updated_at: now]],
          conflict_target: [:feature_flag_id, :account_id]
        )
        |> case do
          {:ok, _link} ->
            maybe_audit(scope, "feature_flag.account_override_set", flag, %{
              "name" => flag.name,
              "account_id" => account.id,
              "account_slug" => account.slug,
              "enabled" => enabled
            })

            {:ok, account}

          {:error, changeset} ->
            {:error, changeset}
        end
      end)

    with {:ok, account} <- result do
      after_mutation(:account_override_set, flag)
      {:ok, account}
    end
  end

  @doc """
  Turns `flag` on for `account`. Backwards-compatible shorthand for
  `set_account_override(flag, account, true)`.
  """
  @spec add_account(Flag.t(), Account.t()) :: {:ok, Account.t()} | {:error, Ecto.Changeset.t()}
  def add_account(%Flag{} = flag, %Account{} = account),
    do: set_account_override(flag, account, true)

  @doc """
  Clears `account_id`'s override on `flag`. Removing one not on the list, or a
  malformed id, is `:ok` and does not evict the cache.
  """
  @spec remove_account(Flag.t(), term()) :: :ok
  def remove_account(%Flag{} = flag, account_id) do
    {:ok, _deleted} = do_remove_account(nil, flag, account_id)
    :ok
  end

  @doc """
  Superadmin-guarded and audited variant of `remove_account/2`.
  """
  @spec remove_account(Scope.t() | nil, Flag.t(), term()) :: :ok | {:error, :unauthorized}
  def remove_account(scope, %Flag{} = flag, account_id) do
    with :ok <- guard_superadmin(scope) do
      {:ok, _deleted} = do_remove_account(scope, flag, account_id)
      :ok
    end
  end

  defp do_remove_account(scope, %Flag{} = flag, account_id) do
    case Ecto.UUID.cast(account_id) do
      {:ok, uuid} ->
        {:ok, deleted} = delete_account_override_tx(scope, flag, uuid)
        if deleted > 0, do: after_mutation(:account_override_cleared, flag)
        {:ok, deleted}

      :error ->
        {:ok, 0}
    end
  end

  defp delete_account_override_tx(scope, %Flag{id: flag_id} = flag, uuid) do
    Repo.transact(fn ->
      {deleted, _} =
        Repo.delete_all(
          from fa in FlagAccount,
            where: fa.feature_flag_id == ^flag_id and fa.account_id == ^uuid
        )

      if deleted > 0 do
        maybe_audit(scope, "feature_flag.account_override_cleared", flag, %{
          "name" => flag.name,
          "account_id" => uuid
        })
      end

      {:ok, deleted}
    end)
  end

  @doc """
  Clears every per-account override on `flag`. Returns `{:ok, cleared_count}`.
  Does not evict the cache when no overrides existed.
  """
  @spec clear_account_overrides(Flag.t()) :: {:ok, non_neg_integer()}
  def clear_account_overrides(%Flag{} = flag), do: do_clear_account_overrides(nil, flag)

  @doc """
  Superadmin-guarded and audited variant of `clear_account_overrides/1`.
  """
  @spec clear_account_overrides(Scope.t() | nil, Flag.t()) ::
          {:ok, non_neg_integer()} | {:error, :unauthorized}
  def clear_account_overrides(scope, %Flag{} = flag) do
    with :ok <- guard_superadmin(scope) do
      do_clear_account_overrides(scope, flag)
    end
  end

  defp do_clear_account_overrides(scope, %Flag{id: flag_id} = flag) do
    {:ok, deleted} =
      Repo.transact(fn ->
        {deleted, _} =
          Repo.delete_all(from fa in FlagAccount, where: fa.feature_flag_id == ^flag_id)

        if deleted > 0 do
          maybe_audit(scope, "feature_flag.account_overrides_cleared", flag, %{
            "name" => flag.name,
            "cleared_count" => deleted
          })
        end

        {:ok, deleted}
      end)

    if deleted > 0, do: after_mutation(:account_overrides_cleared, flag)
    {:ok, deleted}
  end

  @doc """
  Sets a per-user override on `flag` (`enabled: true` forces on; `false` forces
  off). Upserts cleanly if an override already exists.
  """
  @spec set_user_override(Flag.t(), User.t(), boolean()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def set_user_override(%Flag{} = flag, %User{} = user, enabled) when is_boolean(enabled) do
    do_set_user_override(nil, flag, user, enabled)
  end

  @doc "Superadmin-guarded and audited variant of `set_user_override/3`."
  @spec set_user_override(Scope.t() | nil, Flag.t(), User.t(), boolean()) ::
          {:ok, User.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def set_user_override(scope, %Flag{} = flag, %User{} = user, enabled)
      when is_boolean(enabled) do
    with :ok <- guard_superadmin(scope) do
      do_set_user_override(scope, flag, user, enabled)
    end
  end

  defp do_set_user_override(scope, flag, user, enabled) do
    now = DateTime.utc_now(:second)

    result =
      Repo.transact(fn ->
        flag
        |> FlagUser.changeset(user, enabled)
        |> Repo.insert(
          on_conflict: [set: [enabled: enabled, updated_at: now]],
          conflict_target: [:feature_flag_id, :user_id]
        )
        |> case do
          {:ok, _link} ->
            maybe_audit(scope, "feature_flag.user_override_set", flag, %{
              "name" => flag.name,
              "user_id" => user.id,
              "user_email" => user.email,
              "enabled" => enabled
            })

            {:ok, user}

          {:error, changeset} ->
            {:error, changeset}
        end
      end)

    with {:ok, user} <- result do
      after_mutation(:user_override_set, flag)
      {:ok, user}
    end
  end

  @doc """
  Clears `user_id`'s override on `flag`. Removing one not on the list, or a
  malformed id, is `:ok` and does not evict the cache.
  """
  @spec remove_user_override(Flag.t(), term()) :: :ok
  def remove_user_override(%Flag{} = flag, user_id) do
    {:ok, _deleted} = do_remove_user_override(nil, flag, user_id)
    :ok
  end

  @doc "Superadmin-guarded and audited variant of `remove_user_override/2`."
  @spec remove_user_override(Scope.t() | nil, Flag.t(), term()) :: :ok | {:error, :unauthorized}
  def remove_user_override(scope, %Flag{} = flag, user_id) do
    with :ok <- guard_superadmin(scope) do
      {:ok, _deleted} = do_remove_user_override(scope, flag, user_id)
      :ok
    end
  end

  defp do_remove_user_override(scope, %Flag{} = flag, user_id) do
    case Ecto.UUID.cast(user_id) do
      {:ok, uuid} ->
        {:ok, deleted} = delete_user_override_tx(scope, flag, uuid)
        if deleted > 0, do: after_mutation(:user_override_cleared, flag)
        {:ok, deleted}

      :error ->
        {:ok, 0}
    end
  end

  defp delete_user_override_tx(scope, %Flag{id: flag_id} = flag, uuid) do
    Repo.transact(fn ->
      {deleted, _} =
        Repo.delete_all(
          from fu in FlagUser,
            where: fu.feature_flag_id == ^flag_id and fu.user_id == ^uuid
        )

      if deleted > 0 do
        maybe_audit(scope, "feature_flag.user_override_cleared", flag, %{
          "name" => flag.name,
          "user_id" => uuid
        })
      end

      {:ok, deleted}
    end)
  end

  @doc """
  Sets a group override on `flag` (`enabled: true` forces on; `false` forces
  off). Validates `group_key` against `GoodBase.FeatureFlags.GroupCatalog`.
  """
  @spec set_group_override(Flag.t(), String.t(), boolean()) ::
          {:ok, FlagGroup.t()} | {:error, Ecto.Changeset.t()}
  def set_group_override(%Flag{} = flag, group_key, enabled)
      when is_binary(group_key) and is_boolean(enabled) do
    do_set_group_override(nil, flag, group_key, enabled)
  end

  @doc "Superadmin-guarded and audited variant of `set_group_override/3`."
  @spec set_group_override(Scope.t() | nil, Flag.t(), String.t(), boolean()) ::
          {:ok, FlagGroup.t()} | {:error, :unauthorized | Ecto.Changeset.t()}
  def set_group_override(scope, %Flag{} = flag, group_key, enabled)
      when is_binary(group_key) and is_boolean(enabled) do
    with :ok <- guard_superadmin(scope) do
      do_set_group_override(scope, flag, group_key, enabled)
    end
  end

  defp do_set_group_override(scope, flag, group_key, enabled) do
    now = DateTime.utc_now(:second)

    result =
      Repo.transact(fn ->
        flag
        |> FlagGroup.changeset(group_key, enabled)
        |> Repo.insert(
          on_conflict: [set: [enabled: enabled, updated_at: now]],
          conflict_target: [:feature_flag_id, :group_key]
        )
        |> case do
          {:ok, link} ->
            maybe_audit(scope, "feature_flag.group_override_set", flag, %{
              "name" => flag.name,
              "group_key" => group_key,
              "enabled" => enabled
            })

            {:ok, link}

          {:error, changeset} ->
            {:error, changeset}
        end
      end)

    with {:ok, link} <- result do
      after_mutation(:group_override_set, flag)
      {:ok, link}
    end
  end

  @doc """
  Clears `group_key`'s override on `flag`. Works for both catalog groups and
  orphaned group keys left from earlier deploys. Removing an absent key is
  `:ok` and does not evict the cache.
  """
  @spec remove_group_override(Flag.t(), term()) :: :ok
  def remove_group_override(%Flag{} = flag, group_key) do
    {:ok, _deleted} = do_remove_group_override(nil, flag, group_key)
    :ok
  end

  @doc "Superadmin-guarded and audited variant of `remove_group_override/2`."
  @spec remove_group_override(Scope.t() | nil, Flag.t(), term()) :: :ok | {:error, :unauthorized}
  def remove_group_override(scope, %Flag{} = flag, group_key) do
    with :ok <- guard_superadmin(scope) do
      {:ok, _deleted} = do_remove_group_override(scope, flag, group_key)
      :ok
    end
  end

  defp do_remove_group_override(scope, %Flag{id: flag_id} = flag, group_key)
       when is_binary(group_key) and group_key != "" do
    {:ok, deleted} =
      Repo.transact(fn ->
        {deleted, _} =
          Repo.delete_all(
            from fg in FlagGroup,
              where: fg.feature_flag_id == ^flag_id and fg.group_key == ^group_key
          )

        if deleted > 0 do
          maybe_audit(scope, "feature_flag.group_override_cleared", flag, %{
            "name" => flag.name,
            "group_key" => group_key
          })
        end

        {:ok, deleted}
      end)

    if deleted > 0, do: after_mutation(:group_override_cleared, flag)
    {:ok, deleted}
  end

  defp do_remove_group_override(_scope, _flag, _group_key), do: {:ok, 0}

  @doc """
  Superadmin-guarded per-account override update for the `/admin/accounts/:id`
  console.

  Accepts `:allow`, `:deny`, or `:inherit` (as well as legacy booleans `true`
  for `:allow` and `false` for `:inherit`). Re-verifies non-impersonating
  superadmin status against Postgres before mutating.
  """
  @spec set_account_flag(Scope.t() | nil, term(), Account.t(), override_state() | boolean()) ::
          {:ok, Flag.t()} | {:error, :unauthorized | :not_found | Ecto.Changeset.t()}
  def set_account_flag(scope, flag_id, %Account{} = account, true),
    do: set_account_flag(scope, flag_id, account, :allow)

  def set_account_flag(scope, flag_id, %Account{} = account, false),
    do: set_account_flag(scope, flag_id, account, :inherit)

  def set_account_flag(scope, flag_id, %Account{} = account, state)
      when state in [:allow, :deny, :inherit] do
    with :ok <- guard_superadmin(scope),
         {:ok, flag} <- get_flag(flag_id) do
      apply_account_flag(scope, flag, account, state)
    end
  end

  defp apply_account_flag(scope, flag, account, :allow) do
    with {:ok, _account} <- do_set_account_override(scope, flag, account, true), do: {:ok, flag}
  end

  defp apply_account_flag(scope, flag, account, :deny) do
    with {:ok, _account} <- do_set_account_override(scope, flag, account, false), do: {:ok, flag}
  end

  defp apply_account_flag(scope, flag, account, :inherit) do
    {:ok, _deleted} = do_remove_account(scope, flag, account.id)
    {:ok, flag}
  end

  @doc """
  Verifies that `scope` belongs to a non-impersonating superadmin in Postgres.

  Returns `:ok` or `{:error, :unauthorized}`.
  """
  @spec authorize_superadmin(Scope.t() | nil) :: :ok | {:error, :unauthorized}
  def authorize_superadmin(scope), do: guard_superadmin(scope)

  defp guard_superadmin(%Scope{impersonator: nil, user: %User{id: id, superadmin: true}}) do
    if Repo.exists?(from u in User, where: u.id == ^id and u.superadmin),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp guard_superadmin(_scope), do: {:error, :unauthorized}

  defp maybe_audit(nil, _action, _flag, _metadata), do: :ok

  defp maybe_audit(%Scope{} = scope, action, %Flag{id: flag_id}, metadata) do
    Audit.log(scope, action, {"feature_flag", flag_id}, metadata: metadata)
  end

  @doc """
  Combines all database flags (`list_flags/0`) and declared catalog definitions
  (`GoodBase.FeatureFlags.Catalog.all/0`), classifying each entry by lifecycle
  status:

    * `:past_sunset` — declared in the catalog with `sunset_on` before `today`
    * `:configured` — present in both the catalog and Postgres (not past sunset)
    * `:unconfigured` — declared in the catalog, not yet created in Postgres
    * `:unregistered` — exists in Postgres, not declared in any catalog source
  """
  @spec list_catalog_entries(Date.t()) :: [catalog_entry()]
  def list_catalog_entries(today \\ Date.utc_today()) do
    flags_by_name = Map.new(list_flags(), &{&1.name, &1})
    defs_by_name = Map.new(Catalog.all(), &{&1.name, &1})

    all_names =
      flags_by_name
      |> Map.keys()
      |> Kernel.++(Map.keys(defs_by_name))
      |> Enum.uniq()
      |> Enum.sort()

    Enum.map(all_names, fn name ->
      flag = Map.get(flags_by_name, name)
      definition = Map.get(defs_by_name, name)

      %{
        name: name,
        flag: flag,
        definition: definition,
        status: classify_catalog_entry(flag, definition, today)
      }
    end)
  end

  defp classify_catalog_entry(flag, %Definition{sunset_on: %Date{} = sunset_on}, today) do
    cond do
      Date.compare(today, sunset_on) == :gt -> :past_sunset
      not is_nil(flag) -> :configured
      true -> :unconfigured
    end
  end

  defp classify_catalog_entry(%Flag{}, %Definition{}, _today), do: :configured
  defp classify_catalog_entry(nil, %Definition{}, _today), do: :unconfigured
  defp classify_catalog_entry(%Flag{}, nil, _today), do: :unregistered

  @doc """
  Bulk-loads every database flag and its overrides in fixed queries and
  populates the local node's cache (`GoodBase.Cache.put_local!/3`) without
  broadcasting invalidations to peer nodes.

  Returns `{:ok, count}` of cached flags (`0` when caching or the flag TTL is
  disabled).
  """
  @spec warm_cache() :: {:ok, non_neg_integer()}
  def warm_cache do
    soft_ttl_s = Settings.get("cache:feature_flags_ttl_seconds")
    stale_ttl_s = Settings.get("cache:feature_flags_stale_ttl_seconds")

    if Cache.enabled?() and soft_ttl_s > 0 do
      now_ms = System.system_time(:millisecond)
      flags = Repo.all(Flag)

      accounts_by_flag =
        Repo.all(from fa in FlagAccount, select: {fa.feature_flag_id, fa.account_id, fa.enabled})
        |> group_overrides()

      users_by_flag =
        Repo.all(from fu in FlagUser, select: {fu.feature_flag_id, fu.user_id, fu.enabled})
        |> group_overrides()

      groups_by_flag =
        Repo.all(from fg in FlagGroup, select: {fg.feature_flag_id, fg.group_key, fg.enabled})
        |> group_overrides()

      Enum.each(flags, fn flag ->
        snapshot = %{
          enabled: flag.enabled,
          rollout_type: flag.rollout_type,
          rollout_basis_points: flag.rollout_basis_points,
          user_overrides: Map.get(users_by_flag, flag.id, %{}),
          account_overrides: Map.get(accounts_by_flag, flag.id, %{}),
          group_overrides: Map.get(groups_by_flag, flag.id, %{})
        }

        put_local_envelope(flag.name, snapshot, soft_ttl_s, stale_ttl_s, now_ms)
      end)

      {:ok, length(flags)}
    else
      {:ok, 0}
    end
  end

  defp group_overrides(rows) do
    Enum.reduce(rows, %{}, fn {flag_id, key, enabled}, acc ->
      Map.update(acc, flag_id, %{key => enabled}, &Map.put(&1, key, enabled))
    end)
  end

  @doc """
  Evicts cached entries across the cluster for every flag in Postgres and every
  flag declared in `GoodBase.FeatureFlags.Catalog`, leaving unrelated
  `GoodBase.Cache` keys untouched.
  """
  @spec flush_cache() :: :ok
  def flush_cache do
    db_names = Repo.all(from f in Flag, select: f.name)
    catalog_names = Enum.map(Catalog.all(), & &1.name)

    (db_names ++ catalog_names)
    |> Enum.uniq()
    |> Enum.each(&evict/1)

    :ok
  end

  defp after_mutation(action, %Flag{id: id, name: name}) do
    evict(name)
    Telemetry.emit_changed(action, name, id)
    :ok
  end

  @doc """
  Fetches a cached evaluation snapshot for `name`, refreshing from Postgres on soft
  expiry and falling back to stale data on transient database errors.

  Accepts optional test hooks (`:loader`, `:now_ms`, `:backoff_ms`).
  """
  @spec fetch_flag(String.t(), keyword()) :: map() | :missing
  def fetch_flag(name, opts \\ []) when is_binary(name) do
    soft_ttl_s = Settings.get("cache:feature_flags_ttl_seconds")
    stale_ttl_s = Settings.get("cache:feature_flags_stale_ttl_seconds")
    fail_closed? = Settings.get("cache:feature_flags_fail_closed_on_error")
    loader = Keyword.get(opts, :loader, fn -> load_flag(name) end)
    now_ms = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
    backoff_ms = Keyword.get(opts, :backoff_ms, @error_backoff_ms)

    if Cache.enabled?() and soft_ttl_s > 0 do
      fetch_cached_flag(name, loader, soft_ttl_s, stale_ttl_s, fail_closed?, now_ms, backoff_ms)
    else
      load_cold_miss(name, loader, fail_closed?)
    end
  end

  defp fetch_cached_flag(name, loader, soft_ttl_s, stale_ttl_s, fail_closed?, now_ms, backoff_ms) do
    case Cache.get!(cache_key(name)) do
      {:v1, snapshot, soft_expires_at, hard_expires_at} when now_ms < soft_expires_at ->
        _ = hard_expires_at
        snapshot

      {:v1, stale_snapshot, _soft_expired, hard_expires_at}
      when stale_ttl_s > 0 and now_ms < hard_expires_at ->
        refresh_stale_flag(
          name,
          loader,
          stale_snapshot,
          hard_expires_at,
          soft_ttl_s,
          stale_ttl_s,
          now_ms,
          backoff_ms
        )

      _miss_or_hard_expired ->
        load_and_store_cold_miss(
          name,
          loader,
          soft_ttl_s,
          stale_ttl_s,
          fail_closed?,
          now_ms,
          backoff_ms
        )
    end
  end

  defp refresh_stale_flag(
         name,
         loader,
         stale_snapshot,
         hard_expires_at,
         soft_ttl_s,
         stale_ttl_s,
         now_ms,
         backoff_ms
       ) do
    claim_refresh_lease(name, stale_snapshot, hard_expires_at, now_ms, backoff_ms)

    case run_loader(loader) do
      {:ok, fresh, duration} ->
        after_ms = after_loader_ms(now_ms, duration)
        put_local_envelope(name, fresh, soft_ttl_s, stale_ttl_s, after_ms)
        fresh

      {:transient_error, error, duration} ->
        Logger.warning(
          "FeatureFlags serving stale cache for #{inspect(name)} after transient DB error: #{Exception.message(error)}"
        )

        Telemetry.emit_load_error(name, error, duration, %{stale_fallback?: true})

        after_ms = after_loader_ms(now_ms, duration)
        store_stale_backoff(name, stale_snapshot, hard_expires_at, after_ms, backoff_ms)
        stale_snapshot

      {:fatal_error, error, stacktrace, duration} ->
        Telemetry.emit_load_error(name, error, duration, %{stale_fallback?: false})
        reraise error, stacktrace
    end
  end

  defp claim_refresh_lease(name, stale_snapshot, hard_expires_at, now_ms, backoff_ms) do
    lease_soft = min(now_ms + backoff_ms, hard_expires_at)
    lease_ttl = max(1_000, hard_expires_at - now_ms)

    Cache.put_local!(
      cache_key(name),
      {:v1, stale_snapshot, lease_soft, hard_expires_at},
      ttl: lease_ttl
    )
  end

  defp store_stale_backoff(name, stale_snapshot, hard_expires_at, after_ms, backoff_ms)
       when after_ms < hard_expires_at do
    next_soft = min(after_ms + backoff_ms, hard_expires_at)
    remaining_ttl = max(1_000, hard_expires_at - after_ms)

    Cache.put_local!(
      cache_key(name),
      {:v1, stale_snapshot, next_soft, hard_expires_at},
      ttl: remaining_ttl
    )
  end

  defp store_stale_backoff(_name, _stale_snapshot, _hard_expires_at, _after_ms, _backoff_ms),
    do: :ok

  defp load_and_store_cold_miss(
         name,
         loader,
         soft_ttl_s,
         stale_ttl_s,
         fail_closed?,
         now_ms,
         backoff_ms
       ) do
    case run_loader(loader) do
      {:ok, fresh, duration} ->
        after_ms = after_loader_ms(now_ms, duration)
        put_local_envelope(name, fresh, soft_ttl_s, stale_ttl_s, after_ms)
        fresh

      {:transient_error, error, duration} ->
        result = handle_cold_transient_error(name, error, duration, fail_closed?)
        after_ms = after_loader_ms(now_ms, duration)
        store_cold_fail_closed_backoff(name, after_ms, backoff_ms)
        result

      {:fatal_error, error, stacktrace, duration} ->
        Telemetry.emit_load_error(name, error, duration, %{stale_fallback?: false})
        reraise error, stacktrace
    end
  end

  defp store_cold_fail_closed_backoff(name, after_ms, backoff_ms) when backoff_ms > 0 do
    backoff_until = after_ms + backoff_ms

    Cache.put_local!(
      cache_key(name),
      {:v1, :missing, backoff_until, backoff_until},
      ttl: backoff_ms
    )
  end

  defp store_cold_fail_closed_backoff(_name, _after_ms, _backoff_ms), do: :ok

  defp load_cold_miss(name, loader, fail_closed?) do
    case run_loader(loader) do
      {:ok, fresh, _duration} ->
        fresh

      {:transient_error, error, duration} ->
        handle_cold_transient_error(name, error, duration, fail_closed?)

      {:fatal_error, error, stacktrace, duration} ->
        Telemetry.emit_load_error(name, error, duration, %{stale_fallback?: false})
        reraise error, stacktrace
    end
  end

  defp handle_cold_transient_error(name, error, duration, true) do
    Logger.error(
      "FeatureFlags failing closed for #{inspect(name)} on cold cache miss after transient DB error: #{Exception.message(error)}"
    )

    Telemetry.emit_load_error(name, error, duration, %{stale_fallback?: false})
    :missing
  end

  defp handle_cold_transient_error(name, error, duration, false) do
    Telemetry.emit_load_error(name, error, duration, %{stale_fallback?: false})
    raise error
  end

  defp run_loader(loader) do
    start = System.monotonic_time()

    try do
      {:ok, loader.(), System.monotonic_time() - start}
    rescue
      error in [DBConnection.ConnectionError, Postgrex.Error] ->
        {:transient_error, error, System.monotonic_time() - start}

      error ->
        {:fatal_error, error, __STACKTRACE__, System.monotonic_time() - start}
    end
  end

  defp after_loader_ms(now_ms, duration) do
    now_ms + System.convert_time_unit(duration, :native, :millisecond)
  end

  defp put_local_envelope(name, snapshot, soft_ttl_s, stale_ttl_s, now_ms) do
    soft_ttl_ms = jittered_ttl_ms(soft_ttl_s)
    hard_ttl_ms = soft_ttl_ms + :timer.seconds(stale_ttl_s)
    soft_expires_at = now_ms + soft_ttl_ms
    hard_expires_at = now_ms + hard_ttl_ms

    Cache.put_local!(
      cache_key(name),
      {:v1, snapshot, soft_expires_at, hard_expires_at},
      ttl: hard_ttl_ms
    )
  end

  @doc """
  Returns a TTL in milliseconds for `seconds` with uniform ±10% jitter, clamped to at least 1s.
  """
  @spec jittered_ttl_ms(pos_integer()) :: pos_integer()
  def jittered_ttl_ms(seconds) when is_integer(seconds) and seconds > 0 do
    base_ms = :timer.seconds(seconds)
    tenth = div(base_ms, 10)
    offset = Enum.random(-tenth..tenth)
    max(1_000, base_ms + offset)
  end

  defp load_flag(name) do
    start = System.monotonic_time()

    query =
      from f in Flag,
        where: f.name == ^name,
        select: {
          f.enabled,
          f.rollout_type,
          f.rollout_basis_points,
          fragment(
            "COALESCE((SELECT jsonb_object_agg(account_id::text, enabled) FROM feature_flag_accounts WHERE feature_flag_id = ?), '{}'::jsonb)",
            f.id
          ),
          fragment(
            "COALESCE((SELECT jsonb_object_agg(user_id::text, enabled) FROM feature_flag_users WHERE feature_flag_id = ?), '{}'::jsonb)",
            f.id
          ),
          fragment(
            "COALESCE((SELECT jsonb_object_agg(group_key, enabled) FROM feature_flag_groups WHERE feature_flag_id = ?), '{}'::jsonb)",
            f.id
          )
        }

    case Repo.one(query) do
      nil ->
        Telemetry.emit_load(name, :missing, 0, System.monotonic_time() - start)
        :missing

      {enabled, rollout_type, rollout_basis_points, account_overrides, user_overrides,
       group_overrides} ->
        snapshot = %{
          enabled: enabled,
          rollout_type: rollout_type,
          rollout_basis_points: rollout_basis_points,
          user_overrides: user_overrides,
          account_overrides: account_overrides,
          group_overrides: group_overrides
        }

        override_count =
          map_size(user_overrides) +
            map_size(account_overrides) +
            map_size(group_overrides)

        Telemetry.emit_load(name, :found, override_count, System.monotonic_time() - start)
        snapshot
    end
  end

  defp evict(name), do: Cache.delete!(cache_key(name))

  defp cache_key(name), do: {:feature_flag, :v1, name}
end
