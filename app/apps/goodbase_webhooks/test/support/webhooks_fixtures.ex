defmodule GoodBase.WebhooksFixtures do
  @moduledoc """
  Webhook test data. `endpoint_fixture/2` inserts directly, skipping the
  context's permission checks, the URL guard and the endpoint cap.
  """

  alias GoodBase.Repo
  alias GoodBase.Webhooks.Endpoint

  @doc "A new member of `account` holding only `permissions`, through a custom role."
  @spec member_with_permissions(GoodBase.Accounts.Account.t(), [String.t()]) ::
          GoodBase.Accounts.User.t()
  def member_with_permissions(account, permissions) do
    user = GoodBase.AccountsFixtures.user_fixture()
    account_user = GoodBase.AccountsFixtures.account_user_fixture(user, account, nil)
    role = GoodBase.AuthorizationFixtures.role_fixture(account, permissions: permissions)
    :ok = GoodBase.AuthorizationFixtures.assign_role(account_user, role)
    user
  end

  @doc "A scope for a new member of `account` holding only `permissions`."
  @spec scope_with_permissions(GoodBase.Accounts.Account.t(), [String.t()]) ::
          GoodBase.Accounts.Scope.t()
  def scope_with_permissions(account, permissions) do
    user = member_with_permissions(account, permissions)
    GoodBase.AuthorizationFixtures.account_scope_fixture(user, account)
  end

  @doc "An enabled endpoint in `account`, subscribed to `example:*` unless `attrs` says otherwise."
  @spec endpoint_fixture(GoodBase.Accounts.Account.t(), keyword() | map()) :: Endpoint.t()
  def endpoint_fixture(account, attrs \\ []) do
    attrs = Map.new(attrs)

    %Endpoint{
      account_id: account.id,
      url:
        Map.get(attrs, :url, "https://hooks.example.com/#{System.unique_integer([:positive])}"),
      description: Map.get(attrs, :description),
      event_types: Map.get(attrs, :event_types, ["example:*"]),
      secret: Map.get(attrs, :secret, Endpoint.new_secret()),
      enabled: Map.get(attrs, :enabled, true),
      disabled_reason: Map.get(attrs, :disabled_reason),
      failing_since: Map.get(attrs, :failing_since)
    }
    |> Repo.insert!()
  end
end
