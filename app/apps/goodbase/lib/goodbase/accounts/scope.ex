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

  Keep product-specific context in `assigns` via a configured scope loader.
  """

  alias GoodBase.Accounts.{
    Account,
    AccountUser,
    AdminApiKey,
    ScopeLoader,
    ServiceAccount,
    User
  }

  defstruct user: nil,
            service_account: nil,
            service_credential: nil,
            execution: nil,
            assigns: %{},
            account: nil,
            account_user: nil,
            permissions: MapSet.new(),
            granted_permissions: nil,
            allowed_permissions: nil,
            owner?: false,
            impersonator: nil,
            admin_api_key: nil

  @type t :: %__MODULE__{
          user: User.t() | nil,
          service_account: ServiceAccount.t() | nil,
          service_credential: service_credential() | nil,
          execution: map() | nil,
          assigns: map(),
          account: Account.t() | nil,
          account_user: AccountUser.t() | nil,
          permissions: MapSet.t(String.t()),
          granted_permissions: MapSet.t(String.t()) | nil,
          allowed_permissions: MapSet.t(String.t()) | nil,
          owner?: boolean(),
          impersonator: impersonator() | nil,
          admin_api_key: admin_api_key() | nil
        }

  @typedoc """
  The external credential a service account authenticated with. A service
  account scope carries this or an `execution`, never both.
  """
  @type service_credential :: %{
          kind: :api_key | :oauth_client,
          id: Ecto.UUID.t(),
          oauth_client_id: Ecto.UUID.t() | nil,
          scopes: [String.t()]
        }

  @typedoc """
  An installation-wide admin API key authenticating this scope. When
  `cross_account: true` and `account` is set, the scope acts on that selected
  account without a membership (`account_user` stays `nil` and `owner?` stays
  `false`).
  """
  @type admin_api_key :: %{
          id: Ecto.UUID.t(),
          cross_account: boolean()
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

  @doc "Identifies a principal without granting authority. Mixed identities are invalid."
  @spec principal(t() | nil) ::
          {:service_account, Ecto.UUID.t(), pos_integer()}
          | {:membership, Ecto.UUID.t()}
          | {:admin_api_key, Ecto.UUID.t()}
          | :invalid
          | :unauthenticated
  def principal(%__MODULE__{execution: execution, service_credential: credential})
      when not is_nil(execution) and not is_nil(credential),
      do: :invalid

  def principal(%__MODULE__{service_account: nil, service_credential: credential})
      when not is_nil(credential),
      do: :invalid

  def principal(%__MODULE__{service_account: %{}, execution: nil, service_credential: nil}),
    do: :invalid

  def principal(%__MODULE__{
        service_account: %ServiceAccount{id: id, account_id: a, generation: gen},
        account: %Account{id: a},
        user: nil,
        account_user: nil,
        owner?: false,
        admin_api_key: nil,
        impersonator: nil
      }),
      do: {:service_account, id, gen}

  def principal(%__MODULE__{
        service_account: nil,
        admin_api_key: nil,
        user: %User{id: u},
        account: %Account{id: a},
        account_user: %AccountUser{id: id, user_id: u, account_id: a}
      }),
      do: {:membership, id}

  def principal(%__MODULE__{
        service_account: nil,
        execution: nil,
        user: %User{},
        admin_api_key: %{id: id},
        account_user: nil,
        impersonator: nil
      }),
      do: {:admin_api_key, id}

  def principal(%__MODULE__{
        service_account: nil,
        user: nil,
        account_user: nil,
        admin_api_key: nil,
        execution: nil
      }),
      do: :unauthenticated

  def principal(nil), do: :unauthenticated
  def principal(_), do: :invalid

  @doc """
  Whether the scope is an internal workload, or a service account bound to
  neither an execution nor a credential. Such a scope cannot use interactive
  entry points.
  """
  @spec internal?(term()) :: boolean()
  def internal?(%__MODULE__{execution: execution}) when not is_nil(execution), do: true

  def internal?(%__MODULE__{service_account: service, service_credential: nil})
      when not is_nil(service),
      do: true

  def internal?(_), do: false

  @doc """
  Whether the scope is a service account calling from outside with its own
  credential, and nothing else.
  """
  @spec external_service?(term()) :: boolean()
  def external_service?(%__MODULE__{
        service_account: service,
        service_credential: credential,
        execution: nil,
        user: nil,
        account_user: nil,
        admin_api_key: nil,
        impersonator: nil,
        owner?: false
      })
      when not is_nil(service) and not is_nil(credential),
      do: true

  def external_service?(_), do: false

  @doc """
  Creates a scope for the given user.

  Returns nil if no user is given.
  """
  def for_user(%User{} = user) do
    apply_loaders(%__MODULE__{user: user}, :user)
  end

  def for_user(nil), do: nil

  @doc """
  Whether the scope belongs to a superadmin, the operator of the installation.

  Returns false for `nil`, for a scope without a user, and while
  impersonating, so an impersonating session never reaches `/admin`.
  """
  @spec superadmin?(t() | nil) :: boolean()
  def superadmin?(%__MODULE__{impersonator: %{}}), do: false

  def superadmin?(%__MODULE__{
        service_account: nil,
        service_credential: nil,
        execution: nil,
        user: %User{superadmin: true}
      }),
      do: true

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
  def real_user(%__MODULE__{service_account: s}) when not is_nil(s), do: nil
  def real_user(%__MODULE__{impersonator: %{user: %User{} = user}}), do: user
  def real_user(%__MODULE__{user: user}), do: user
  def real_user(nil), do: nil

  @doc """
  Creates a scope authenticated by an installation-wide admin API key.
  """
  @spec for_admin_api_key(User.t(), AdminApiKey.t()) :: t()
  def for_admin_api_key(%User{} = user, %AdminApiKey{id: id, cross_account: cross_account}) do
    %__MODULE__{
      user: user,
      admin_api_key: %{id: id, cross_account: cross_account}
    }
  end

  @doc """
  Attaches an explicitly selected target account to a cross-account admin API
  key scope, leaving `account_user` unset and `owner?` false.
  """
  @spec with_admin_account(t(), Account.t()) :: t()
  def with_admin_account(
        %__MODULE__{service_account: nil, execution: nil, admin_api_key: %{cross_account: true}} =
          scope,
        %Account{} = account
      ) do
    %{
      scope
      | account: account,
        account_user: nil,
        owner?: false,
        permissions: MapSet.new(),
        assigns: Map.delete(scope.assigns, {ScopeLoader, :account})
    }
  end

  @doc "Whether the scope is authenticated by an admin API key."
  @spec admin_api_key?(t() | nil) :: boolean()
  def admin_api_key?(%__MODULE__{
        service_account: nil,
        service_credential: nil,
        execution: nil,
        admin_api_key: %{id: _}
      }),
      do: true

  def admin_api_key?(_scope), do: false

  @doc "Whether the scope carries a cross-account admin API key grant for a selected account."
  @spec cross_account_admin_api_key?(t() | nil) :: boolean()
  def cross_account_admin_api_key?(%__MODULE__{
        service_account: nil,
        service_credential: nil,
        execution: nil,
        admin_api_key: %{id: _, cross_account: true},
        account: %Account{},
        impersonator: nil
      }),
      do: true

  def cross_account_admin_api_key?(_scope), do: false

  @doc """
  Makes the scope act as `target` for `impersonator`. Load the account
  afterwards, so its membership and permissions are the target's.
  """
  @spec impersonate(t(), User.t(), impersonator()) :: t()
  def impersonate(
        %__MODULE__{service_account: nil, execution: nil} = scope,
        %User{} = target,
        %{user: %User{}} = impersonator
      ),
      do: apply_loaders(%{scope | user: target, impersonator: impersonator, assigns: %{}}, :user)

  @doc "Adds a product-specific value to this scope."
  @spec put_assign(t(), term(), term()) :: t()
  def put_assign(scope, key, value), do: %{scope | assigns: Map.put(scope.assigns, key, value)}

  @doc "Merges product-specific values into this scope."
  @spec merge_assigns(t(), map()) :: t()
  def merge_assigns(scope, values), do: %{scope | assigns: Map.merge(scope.assigns, values)}

  @doc "Reads a value with an optional default."
  @spec get_assign(t(), term(), term()) :: term()
  def get_assign(scope, key, default \\ nil), do: Map.get(scope.assigns, key, default)

  @doc "Runs configured loaders in order, accepting only changes to assigns."
  @spec apply_loaders(t(), ScopeLoader.context()) :: t()
  defdelegate apply_loaders(scope, context), to: ScopeLoader, as: :load
end
