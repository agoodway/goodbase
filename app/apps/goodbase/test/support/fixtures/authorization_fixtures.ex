defmodule GoodBase.AuthorizationFixtures do
  @moduledoc "Test helpers for roles, assignments and scopes."

  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization
  alias GoodBase.Authorization.Role

  @doc "Inserts a custom role in the account. Defaults to a unique name and no permissions."
  @spec role_fixture(GoodBase.Accounts.Account.t(), map() | keyword()) :: Role.t()
  def role_fixture(account, attrs \\ %{}) do
    attrs =
      Enum.into(attrs, %{name: "Role #{System.unique_integer([:positive])}", permissions: []})

    {:ok, role} =
      %Role{account_id: account.id, role_permissions: []}
      |> Role.changeset(attrs)
      |> GoodBase.Repo.insert()

    role
  end

  @doc "A scope for the user loaded for the account. The user must be a member."
  @spec account_scope_fixture(GoodBase.Accounts.User.t(), GoodBase.Accounts.Account.t()) ::
          GoodBase.Accounts.Scope.t()
  def account_scope_fixture(user, account) do
    {:ok, scope} = Authorization.load_scope(Scope.for_user(user), account)
    scope
  end

  @doc "Assigns the role to the membership without a permission check."
  @spec assign_role(GoodBase.Accounts.AccountUser.t(), Role.t()) :: :ok
  def assign_role(account_user, role),
    do: Authorization.assign_initial_roles(account_user, [role])

  @doc "A user who is a member of a new account holding the template role `key`."
  @spec member_with_template_role(String.t()) :: %{
          user: GoodBase.Accounts.User.t(),
          account: GoodBase.Accounts.Account.t()
        }
  def member_with_template_role(key) do
    account = GoodBase.AccountsFixtures.account_fixture()
    user = GoodBase.AccountsFixtures.user_fixture()
    GoodBase.AccountsFixtures.account_user_fixture(user, account, String.to_existing_atom(key))
    %{user: user, account: account}
  end

  @doc """
  A user who is a member of a new account holding one custom role with
  `permissions:`. Returns the role too, so a test can change its grants.
  """
  @spec member_with_custom_role(keyword()) :: %{
          user: GoodBase.Accounts.User.t(),
          account: GoodBase.Accounts.Account.t(),
          role: Role.t()
        }
  def member_with_custom_role(opts) do
    account = GoodBase.AccountsFixtures.account_fixture()
    user = GoodBase.AccountsFixtures.user_fixture()
    account_user = GoodBase.AccountsFixtures.account_user_fixture(user, account, nil)
    role = role_fixture(account, permissions: Keyword.fetch!(opts, :permissions))
    :ok = assign_role(account_user, role)
    %{user: user, account: account, role: role}
  end

  defmodule FixtureFeature do
    @moduledoc "Stands in for a user app's feature; gives tests a permission Admin does not hold."

    @behaviour GoodBase.Authorization.Feature

    alias GoodBase.Authorization.Permission

    @impl true
    def key, do: "fixture"

    @impl true
    def name, do: "Fixture"

    @impl true
    def permissions do
      [
        %Permission{
          name: "fixture:view",
          description: "See fixture things",
          default_roles: [:admin, :member]
        },
        %Permission{
          name: "fixture:restricted",
          description: "Do restricted fixture things",
          default_roles: []
        }
      ]
    end
  end
end
