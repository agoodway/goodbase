defmodule GoodBaseWeb.Impersonating do
  @moduledoc """
  Applies a session's impersonation (`GoodBase.Accounts.Impersonation`) to
  its scope. `GoodBaseWeb.UserAuth` applies an `:installation` impersonation
  to every request and mount; `GoodBaseWeb.Plugs.LoadAccount` and the
  `:load_account_context` mount hook apply an `:account` impersonation inside
  its account only.

  Each returns `{:ok, scope}` acting as the target, `{:ended, reason}` when
  the check ended the impersonation (the scope then stays the real user's),
  or `:not_applied` when the impersonation doesn't apply here.
  """

  alias GoodBase.Accounts.{Account, Impersonation, Scope}
  alias GoodBase.Authorization

  @type result :: {:ok, Scope.t()} | {:ended, Impersonation.reason() | :ended} | :not_applied

  @doc "Applies an `:installation` impersonation to the real user's scope."
  @spec apply_installation(Scope.t(), Impersonation.t() | nil) :: result()
  def apply_installation(%Scope{} = scope, %Impersonation{kind: :installation} = row) do
    case Impersonation.check(row, scope.user) do
      {:ok, impersonator, target} -> {:ok, Scope.impersonate(scope, target.user, impersonator)}
      {:error, reason} -> {:ended, reason}
    end
  end

  def apply_installation(_scope, _row), do: :not_applied

  @doc """
  Applies an `:account` impersonation of `account` to the real user's scope,
  loading the account for the target.
  """
  @spec apply_account(Scope.t(), Impersonation.t() | nil, Account.t()) :: result()
  def apply_account(
        %Scope{} = scope,
        %Impersonation{kind: :account, account_id: id} = row,
        %Account{id: id} = account
      ) do
    with {:ok, impersonator, target} <- Impersonation.check(row, scope.user),
         {:ok, scope} <-
           scope
           |> Scope.impersonate(target.user, impersonator)
           |> Authorization.load_scope(account) do
      {:ok, scope}
    else
      {:error, :unauthorized} -> {:ended, :revoked}
      {:error, reason} -> {:ended, reason}
    end
  end

  def apply_account(_scope, _row, _account), do: :not_applied

  @doc """
  The scope that finds and loads accounts: the real user's while an
  `:account` impersonation was applied (its target only acts inside the
  account), otherwise `scope` itself, which is the target's during an
  `:installation` impersonation.
  """
  @spec base_scope(Scope.t()) :: Scope.t()
  def base_scope(%Scope{impersonator: %{kind: :account, user: real}}), do: Scope.for_user(real)
  def base_scope(scope), do: scope

  @doc """
  Loads `account` into the scope, as the target of the session's `:account`
  impersonation `row` when it is of this account and still allowed. Returns
  the reason when the check ended it, so the caller can say so.
  """
  @spec load_account(Scope.t(), Impersonation.t() | nil, Account.t()) ::
          {:ok, Scope.t(), atom() | nil} | {:error, :unauthorized}
  def load_account(scope, row, account) do
    scope = base_scope(scope)

    case apply_account(scope, row, account) do
      {:ok, impersonating} ->
        {:ok, impersonating, nil}

      {:ended, reason} ->
        with {:ok, scope} <- Authorization.load_scope(scope, account), do: {:ok, scope, reason}

      :not_applied ->
        with {:ok, scope} <- Authorization.load_scope(scope, account), do: {:ok, scope, nil}
    end
  end

  @doc "The flash message for an impersonation that ended for `reason`, or `nil`."
  @spec ended_message(atom()) :: String.t() | nil
  def ended_message(:expired), do: "Your impersonation expired. You're acting as yourself again."

  def ended_message(:revoked),
    do: "Impersonation ended because you can no longer act as that user."

  def ended_message(_reason), do: nil
end
