defmodule GoodBase.AccountContext do
  @moduledoc """
  Account-scoped access: which accounts a user can reach, and which one to land on.
  """

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, AccountUser, User}

  @doc """
  Lists the active accounts the user belongs to, by name.
  """
  @spec list_user_accounts(User.t()) :: [Account.t()]
  def list_user_accounts(%User{} = user) do
    Accounts.list_user_accounts(user)
  end

  @doc """
  Fetches an active account by ID only when the user is a member of it.
  """
  @spec get_account_for_user(User.t(), String.t() | nil) ::
          {:ok, Account.t()} | {:error, :not_found}
  def get_account_for_user(_user, nil), do: {:error, :not_found}

  def get_account_for_user(%User{} = user, account_id) when is_binary(account_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(account_id),
         %Account{status: :active} = account <- Accounts.get_account(uuid),
         true <- user_has_access?(user, account) do
      {:ok, account}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Fetches an active account by slug only when the user is a member of it. The
  slug is how URLs name an account.
  """
  @spec get_account_for_user_by_slug(User.t(), String.t() | nil) ::
          {:ok, Account.t()} | {:error, :not_found}
  def get_account_for_user_by_slug(%User{} = user, slug) when is_binary(slug) do
    # Anything that is not a well-formed slug cannot name an account, and
    # PostgreSQL text cannot hold some of it (U+0000, invalid UTF-8).
    with true <- Regex.match?(~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/, slug),
         %Account{status: :active} = account <- Accounts.get_account_by_slug(slug),
         true <- user_has_access?(user, account) do
      {:ok, account}
    else
      _ -> {:error, :not_found}
    end
  end

  def get_account_for_user_by_slug(_user, _slug), do: {:error, :not_found}

  @doc "Fetches an active account by slug."
  @spec get_active_account_by_slug(term()) :: {:ok, Account.t()} | {:error, :not_found}
  def get_active_account_by_slug(slug) when is_binary(slug) do
    case Account.valid_slug?(slug) && Accounts.get_active_account_by_slug(slug) do
      %Account{} = account -> {:ok, account}
      _missing -> {:error, :not_found}
    end
  end

  def get_active_account_by_slug(_slug), do: {:error, :not_found}

  @doc """
  Returns whether the user has an unlocked membership in the account.
  """
  @spec user_has_access?(User.t(), Account.t()) :: boolean()
  def user_has_access?(%User{} = user, %Account{} = account) do
    match?(%AccountUser{locked_at: nil}, Accounts.get_account_user(user, account))
  end

  @doc """
  Picks the account to land on: the one last visited in this session when the
  user can still reach it, otherwise their first account by name.
  """
  @spec get_default_account(User.t(), map()) :: {:ok, Account.t()} | {:error, :no_accounts}
  def get_default_account(%User{} = user, session) do
    case get_account_for_user(user, session["last_account_id"]) do
      {:ok, account} -> {:ok, account}
      {:error, :not_found} -> first_account(user)
    end
  end

  defp first_account(user) do
    case list_user_accounts(user) do
      [account | _] -> {:ok, account}
      [] -> {:error, :no_accounts}
    end
  end
end
