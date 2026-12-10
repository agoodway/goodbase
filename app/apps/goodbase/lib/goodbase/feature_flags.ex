defmodule GoodBase.FeatureFlags do
  @moduledoc """
  Feature flags stored in the database.

  A flag is on for an account when it is on globally or the account is on the
  flag's account list. Code checks a flag by name, with the account when it
  has one:

      if GoodBase.FeatureFlags.enabled?(:new_checkout, scope), do: ...

  A flag that does not exist is off, so code can ship its check before the
  flag is created. Superadmins create, switch and delete flags, and edit their
  account lists, at `/admin/feature-flags`. Checks are cached per flag name in
  `GoodBase.Cache` (TTL from the `cache:feature_flags_ttl_seconds` app setting,
  default 5 minutes) and invalidated across nodes on every change.
  """
  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.{Cache, Repo, Settings}
  alias GoodBase.FeatureFlags.{Flag, FlagAccount}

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
    match?(%{enabled: true}, fetch_flag(name))
  end

  def enabled?(name, %Account{id: account_id}) when is_binary(name) do
    case fetch_flag(name) do
      %{enabled: true} -> true
      %{enabled: false, account_ids: account_ids} -> MapSet.member?(account_ids, account_id)
      :missing -> false
    end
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
    with {:ok, flag} <- attrs |> change_flag() |> Repo.insert() do
      evict(flag.name)
      {:ok, flag}
    end
  end

  @doc """
  Switches `flag` on or off for everyone. Its account list is kept. A flag
  deleted meanwhile is an `:id` error.
  """
  @spec set_enabled(Flag.t(), boolean()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def set_enabled(%Flag{} = flag, enabled) when is_boolean(enabled) do
    with {:ok, updated} <-
           flag |> Ecto.Changeset.change(enabled: enabled) |> Repo.update(stale_error_field: :id) do
      evict(updated.name)
      {:ok, updated}
    end
  end

  @doc """
  Deletes `flag` and its account list. Checks of its name answer `false` from
  then on. A flag deleted meanwhile is an `:id` error.
  """
  @spec delete_flag(Flag.t()) :: {:ok, Flag.t()} | {:error, Ecto.Changeset.t()}
  def delete_flag(%Flag{} = flag) do
    with {:ok, deleted} <- Repo.delete(flag, stale_error_field: :id) do
      evict(deleted.name)
      {:ok, deleted}
    end
  end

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
      {:ok, _link} ->
        evict(flag.name)
        {:ok, account}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Takes `account_id` off `flag`'s account list. Removing one not on it, or a
  malformed id, is `:ok`.
  """
  @spec remove_account(Flag.t(), term()) :: :ok
  def remove_account(%Flag{id: flag_id, name: flag_name}, account_id) do
    with {:ok, account_id} <- Ecto.UUID.cast(account_id) do
      {deleted, _} =
        Repo.delete_all(
          from fa in FlagAccount,
            where: fa.feature_flag_id == ^flag_id and fa.account_id == ^account_id
        )

      if deleted > 0, do: evict(flag_name)
    end

    :ok
  end

  defp fetch_flag(name) do
    case Settings.get("cache:feature_flags_ttl_seconds") do
      seconds when seconds > 0 ->
        Cache.read_through(cache_key(name), fn -> load_flag(name) end,
          ttl: :timer.seconds(seconds)
        )

      _zero ->
        load_flag(name)
    end
  end

  defp load_flag(name) do
    case Repo.one(from f in Flag, where: f.name == ^name, select: {f.id, f.enabled}) do
      nil ->
        :missing

      {_id, true} ->
        %{enabled: true}

      {id, false} ->
        account_ids =
          Repo.all(
            from fa in FlagAccount,
              where: fa.feature_flag_id == ^id,
              select: fa.account_id
          )

        %{enabled: false, account_ids: MapSet.new(account_ids)}
    end
  end

  defp evict(name), do: Cache.delete!(cache_key(name))

  defp cache_key(name), do: {:feature_flag, name}
end
