defmodule GoodBase.FeatureFlags do
  @moduledoc """
  Feature flags stored in the database.

  A flag is on for an account when it is on globally or the account is on the
  flag's account list. Code checks a flag by name, with the account when it
  has one:

      if GoodBase.FeatureFlags.enabled?(:new_checkout, scope), do: ...

  A flag that does not exist is off, so code can ship its check before the
  flag is created. Superadmins create, switch and delete flags, and edit their
  account lists, at `/admin/feature-flags`. Every check reads the database, so
  a change applies on every node at once.
  """
  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.FeatureFlags.{Flag, FlagAccount}
  alias GoodBase.Repo

  @doc """
  Whether the flag named `name` exists and is on, globally or for `account`.

  `account` is an `Account`, a `Scope` (its account is used) or `nil`, which
  checks the global state only.
  """
  @spec enabled?(atom() | String.t(), Account.t() | Scope.t() | nil) :: boolean()
  def enabled?(name, account \\ nil)

  def enabled?(name, account) when is_atom(name), do: enabled?(Atom.to_string(name), account)
  def enabled?(name, %Scope{account: account}), do: enabled?(name, account)

  def enabled?(name, nil) when is_binary(name) do
    Repo.exists?(from f in Flag, where: f.name == ^name and f.enabled)
  end

  def enabled?(name, %Account{id: account_id}) when is_binary(name) do
    Repo.exists?(
      from f in Flag,
        as: :flag,
        where: f.name == ^name,
        where:
          f.enabled or
            exists(
              from fa in FlagAccount,
                where: fa.feature_flag_id == parent_as(:flag).id and fa.account_id == ^account_id
            )
    )
  end

  @doc "Every flag, by name, with `account_count` set."
  @spec list_flags() :: [Flag.t()]
  def list_flags do
    counts =
      from fa in FlagAccount,
        group_by: fa.feature_flag_id,
        select: %{id: fa.feature_flag_id, n: count()}

    Repo.all(
      from f in Flag,
        left_join: c in subquery(counts),
        on: c.id == f.id,
        order_by: f.name,
        select_merge: %{account_count: coalesce(c.n, 0)}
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

  @doc "A changeset for a new flag form."
  @spec change_flag(map()) :: Ecto.Changeset.t()
  def change_flag(attrs \\ %{}), do: Flag.create_changeset(%Flag{}, attrs)

  @doc """
  Creates a flag from `:name`, `:description` and `:enabled` (off when not
  given).
  """
  @spec create_flag(map()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def create_flag(attrs) do
    attrs |> change_flag() |> Repo.insert()
  end

  @doc """
  Switches `flag` on or off for everyone. Its account list is kept. A flag
  deleted meanwhile is an `:id` error.
  """
  @spec set_enabled(Flag.t(), boolean()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def set_enabled(%Flag{} = flag, enabled) when is_boolean(enabled) do
    flag |> Ecto.Changeset.change(enabled: enabled) |> Repo.update(stale_error_field: :id)
  end

  @doc """
  Deletes `flag` and its account list. Checks of its name answer `false` from
  then on. A flag deleted meanwhile is an `:id` error.
  """
  @spec delete_flag(Flag.t()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def delete_flag(%Flag{} = flag), do: Repo.delete(flag, stale_error_field: :id)

  @doc "The accounts `flag` is on for, by name."
  @spec list_flag_accounts(Flag.t()) :: [Account.t()]
  def list_flag_accounts(%Flag{id: flag_id}) do
    Repo.all(
      from a in Account,
        join: fa in FlagAccount,
        on: fa.account_id == a.id,
        where: fa.feature_flag_id == ^flag_id,
        order_by: [a.name, a.id]
    )
  end

  @doc """
  Turns `flag` on for `account`. Adding an account already on the list is
  `{:ok, account}` too. A flag deleted meanwhile is a `:feature_flag` error.
  """
  @spec add_account(Flag.t(), Account.t()) :: {:ok, Account.t()} | {:error, Ecto.Changeset.t()}
  def add_account(%Flag{} = flag, %Account{} = account) do
    flag
    |> FlagAccount.changeset(account)
    |> Repo.insert(on_conflict: :nothing, conflict_target: [:feature_flag_id, :account_id])
    |> case do
      {:ok, _link} -> {:ok, account}
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc """
  Takes `account_id` off `flag`'s account list. Removing one not on it, or a
  malformed id, is `:ok`.
  """
  @spec remove_account(Flag.t(), term()) :: :ok
  def remove_account(%Flag{id: flag_id}, account_id) do
    with {:ok, account_id} <- Ecto.UUID.cast(account_id) do
      Repo.delete_all(
        from fa in FlagAccount,
          where: fa.feature_flag_id == ^flag_id and fa.account_id == ^account_id
      )
    end

    :ok
  end
end
