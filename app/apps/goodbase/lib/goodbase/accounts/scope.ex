defmodule GoodBase.Accounts.Scope do
  @moduledoc """
  Defines the scope of the caller to be used throughout the app.

  The `GoodBase.Accounts.Scope` allows public interfaces to receive
  information about the caller, such as if the call is initiated from an
  end-user, and if so, which user. Additionally, such a scope can carry fields
  such as "super user" or other privileges for use in authorization checks,
  or to ensure specific code paths can only be accessed for a given scope.

  It is useful for logging as well as for scoping pubsub subscriptions and
  broadcasts when a caller subscribes to an interface or performs a particular
  action.

  Feel free to extend the fields on this struct to fit the needs of
  growing application requirements.
  """

  alias GoodBase.Accounts.{Account, AccountUser, User}

  defstruct user: nil, account: nil, account_user: nil, permissions: MapSet.new(), owner?: false

  @type t :: %__MODULE__{
          user: User.t() | nil,
          account: Account.t() | nil,
          account_user: AccountUser.t() | nil,
          permissions: MapSet.t(String.t()),
          owner?: boolean()
        }

  @doc """
  Creates a scope for the given user.

  Returns nil if no user is given.
  """
  def for_user(%User{} = user) do
    %__MODULE__{user: user}
  end

  def for_user(nil), do: nil

  @doc """
  Whether the scope belongs to a superadmin, the operator of the installation.

  Returns false for `nil` and for a scope without a user.
  """
  @spec superadmin?(t() | nil) :: boolean()
  def superadmin?(%__MODULE__{user: %User{superadmin: true}}), do: true
  def superadmin?(_scope), do: false
end
