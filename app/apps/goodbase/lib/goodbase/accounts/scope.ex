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

  defstruct user: nil,
            account: nil,
            account_user: nil,
            permissions: MapSet.new(),
            owner?: false,
            impersonator: nil

  @type t :: %__MODULE__{
          user: User.t() | nil,
          account: Account.t() | nil,
          account_user: AccountUser.t() | nil,
          permissions: MapSet.t(String.t()),
          owner?: boolean(),
          impersonator: impersonator() | nil
        }

  @typedoc """
  The real person while the session impersonates another user
  (`GoodBase.Accounts.Impersonation`). `user`, and for an `:account`
  impersonation `account_user`, then name the target, so every context acts
  as the target. Read this field to name the person at the keyboard; use
  `real_user/1` for their user.
  """
  @type impersonator :: %{
          kind: :account | :installation,
          user: User.t(),
          account_user: AccountUser.t() | nil,
          impersonation_id: Ecto.UUID.t(),
          expires_at: DateTime.t()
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

  Returns false for `nil`, for a scope without a user, and while
  impersonating, so an impersonating session never reaches `/admin`.
  """
  @spec superadmin?(t() | nil) :: boolean()
  def superadmin?(%__MODULE__{impersonator: %{}}), do: false
  def superadmin?(%__MODULE__{user: %User{superadmin: true}}), do: true
  def superadmin?(_scope), do: false

  @doc "Whether the scope acts as an impersonated user (see `t:impersonator/0`)."
  @spec impersonating?(t() | nil) :: boolean()
  def impersonating?(%__MODULE__{impersonator: %{}}), do: true
  def impersonating?(_scope), do: false

  @doc """
  The person at the keyboard: the impersonator while impersonating,
  otherwise the scope's user.
  """
  @spec real_user(t() | nil) :: User.t() | nil
  def real_user(%__MODULE__{impersonator: %{user: %User{} = user}}), do: user
  def real_user(%__MODULE__{user: user}), do: user
  def real_user(nil), do: nil

  @doc """
  Makes the scope act as `target` for `impersonator`. Load the account
  afterwards, so its membership and permissions are the target's.
  """
  @spec impersonate(t(), User.t(), impersonator()) :: t()
  def impersonate(%__MODULE__{} = scope, %User{} = target, %{user: %User{}} = impersonator),
    do: %{scope | user: target, impersonator: impersonator}
end
