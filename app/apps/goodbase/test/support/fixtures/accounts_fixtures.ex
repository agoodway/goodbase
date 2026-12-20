defmodule GoodBase.AccountsFixtures do
  @moduledoc """
  Test helpers for creating entities via the `GoodBase.Accounts` context.
  """

  import Ecto.Query

  alias Boruta.Ecto.Client
  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, AdminApiKey, Scope, ServiceAccount, User}
  alias GoodBase.Accounts.ServiceAccount.Permission
  alias GoodBase.{Authorization, Oauth, Repo, ServiceAccounts}
  alias GoodBase.Credentials.Token
  alias GoodBase.Oauth.{GrantLifecycle, ServiceTokens, TokenResource}
  alias GoodBase.ServiceAccounts.Credential

  def unique_user_email, do: "user#{System.unique_integer()}@example.com"
  def valid_user_password, do: "hello world!"

  def valid_user_attributes(attrs \\ %{}) do
    Enum.into(attrs, %{
      email: unique_user_email()
    })
  end

  def unconfirmed_user_fixture(attrs \\ %{}) do
    {:ok, user} =
      attrs
      |> valid_user_attributes()
      |> Accounts.register_user()

    user
  end

  def user_fixture(attrs \\ %{}) do
    user = unconfirmed_user_fixture(attrs)

    token =
      extract_user_token(fn url ->
        Accounts.deliver_login_instructions(user, url)
      end)

    {:ok, {user, _expired_tokens}} =
      Accounts.login_user_by_magic_link(token)

    user
  end

  def superadmin_fixture(attrs \\ %{}) do
    {:ok, user} = attrs |> user_fixture() |> Accounts.set_superadmin(true)
    user
  end

  def user_scope_fixture do
    user = user_fixture()
    user_scope_fixture(user)
  end

  def user_scope_fixture(user) do
    Scope.for_user(user)
  end

  def set_password(user) do
    {:ok, {user, _expired_tokens}} =
      Accounts.update_user_password(user, %{password: valid_user_password()})

    user
  end

  def extract_user_token(fun) do
    {:ok, captured_email} = fun.(&"[TOKEN]#{&1}[TOKEN]")
    [_, token | _] = String.split(captured_email.text_body, "[TOKEN]")
    token
  end

  def override_token_authenticated_at(token, authenticated_at) when is_binary(token) do
    GoodBase.Repo.update_all(
      from(t in Accounts.UserToken,
        where: t.token == ^token
      ),
      set: [authenticated_at: authenticated_at]
    )
  end

  def generate_user_magic_link_token(user) do
    {encoded_token, user_token} = Accounts.UserToken.build_email_token(user, "login")
    GoodBase.Repo.insert!(user_token)
    {encoded_token, user_token.token}
  end

  def offset_user_token(token, amount_to_add, unit) do
    dt = NaiveDateTime.add(NaiveDateTime.utc_now(:second), amount_to_add, unit)

    GoodBase.Repo.update_all(
      from(ut in Accounts.UserToken, where: ut.token == ^token),
      set: [inserted_at: dt, authenticated_at: dt]
    )
  end

  def account_fixture(attrs \\ %{}) do
    {:ok, account} =
      attrs
      |> Enum.into(%{name: "Account #{System.unique_integer([:positive])}"})
      |> Accounts.create_account()

    account
  end

  @doc """
  Adds `user` to `account`. `role` is the template role to assign (`:owner`,
  `:admin` or `:member`), or `nil` for a member holding no roles.
  """
  def account_user_fixture(user, account, role \\ :member) do
    {:ok, account_user} =
      Accounts.create_account_user(%{user_id: user.id, account_id: account.id})

    if role do
      template_role = GoodBase.Authorization.template_role(account.id, to_string(role))
      :ok = GoodBase.Authorization.assign_initial_roles(account_user, [template_role])
    end

    account_user
  end

  @doc """
  An admin API key and its raw token, `{key, token}`, owned by `user` or by a
  new superadmin.

      {key, token} = admin_api_key_fixture()
      {key, token} = admin_api_key_fixture(cross_account: true, scopes: ["api:write"])
      {key, token} = admin_api_key_fixture(superadmin, name: "Deploys")
  """
  @spec admin_api_key_fixture(User.t() | keyword(), keyword()) :: {AdminApiKey.t(), String.t()}
  def admin_api_key_fixture(user_or_attrs \\ [], attrs \\ [])

  def admin_api_key_fixture(attrs, []) when is_list(attrs),
    do: admin_api_key_fixture(superadmin_fixture(), attrs)

  def admin_api_key_fixture(%User{} = user, attrs) do
    attrs = Enum.into(attrs, %{name: "Admin key", scopes: ["api:read", "api:write"]})
    {:ok, created} = Accounts.create_admin_key(Scope.for_user(user), attrs)
    created
  end

  @doc """
  An active service account of `account` holding `permissions`.

      service = service_account_fixture(account, permissions: ["files:view"])

  Options: `:permissions`, `:name`, `:purpose`, `:status`. The account needs no
  owner. Raises for a permission the installation does not offer to service
  accounts; set `external_permissions:` first, with
  `GoodBase.TestEnv.put_env_on_exit(:goodbase, GoodBase.ServiceAccounts, ...)`.
  """
  @spec service_account_fixture(Account.t(), keyword()) :: ServiceAccount.t()
  def service_account_fixture(%Account{} = account, opts \\ []) do
    permissions = Keyword.get(opts, :permissions, [])
    refused = permissions -- MapSet.to_list(ServiceAccounts.delegable_permissions())

    if refused != [],
      do: raise(ArgumentError, "not offered to service accounts: #{inspect(refused)}")

    service =
      Repo.insert!(%ServiceAccount{
        account_id: account.id,
        creator_id: Ecto.UUID.generate(),
        name: opts[:name] || "Service #{System.unique_integer([:positive])}",
        purpose: opts[:purpose] || "Tests",
        reason: "Created",
        status: opts[:status] || :active
      })

    Repo.insert_all(
      Permission,
      Enum.map(permissions, &%{account_id: account.id, service_account_id: service.id, name: &1})
    )

    hd(ServiceAccounts.decorate([service], Authorization.allowed_permissions(account.id)))
  end

  @doc """
  The raw token of a new API key of a service account.

      token = service_account_api_key_fixture(service)
      token = service_account_api_key_fixture(service, scopes: ["api:read"])
      token = service_account_api_key_fixture(account, permissions: ["files:view"])

  Given an account, it creates the service account first, with the
  `service_account_fixture/2` options. Takes the options of
  `service_account_credential_fixture/2`, which also returns the credential.
  """
  @spec service_account_api_key_fixture(ServiceAccount.t() | Account.t(), keyword()) :: String.t()
  def service_account_api_key_fixture(service_or_account, opts \\ []) do
    {_credential, token} = service_account_credential_fixture(service_or_account, opts)
    token
  end

  @doc """
  Like `service_account_api_key_fixture/2`, returning `{credential, token}`.

  Options: `:scopes` (default all four built-in scopes), `:key_name`,
  `:expires_at` (default in a day; a past time makes an expired key).
  """
  @spec service_account_credential_fixture(ServiceAccount.t() | Account.t(), keyword()) ::
          {Credential.t(), String.t()}
  def service_account_credential_fixture(service_or_account, opts \\ [])

  def service_account_credential_fixture(%Account{} = account, opts),
    do: account |> service_account_fixture(opts) |> service_account_credential_fixture(opts)

  def service_account_credential_fixture(%ServiceAccount{} = service, opts) do
    token = Token.generate(Credential.api_key_prefix())

    credential =
      Repo.insert!(%Credential{
        account_id: service.account_id,
        service_account_id: service.id,
        kind: :api_key,
        name: opts[:key_name] || "Test key",
        scopes: opts[:scopes] || ["api:read", "api:write", "mcp:read", "mcp:write"],
        secret_prefix: Token.shown(token),
        secret_hash: Token.hash(token),
        expires_at: opts[:expires_at] || DateTime.add(DateTime.utc_now(), 1, :day),
        created_by_user_id: Ecto.UUID.generate()
      })

    {credential, token}
  end

  @doc """
  An OAuth client of a service account, as `{credential, secret}`. The client's
  id is `credential.oauth_client_id`.

  Takes the options of `service_account_credential_fixture/2`, but has no
  expiry unless given one.
  """
  @spec service_account_oauth_client_fixture(ServiceAccount.t() | Account.t(), keyword()) ::
          {Credential.t(), String.t()}
  def service_account_oauth_client_fixture(service_or_account, opts \\ [])

  def service_account_oauth_client_fixture(%Account{} = account, opts),
    do: account |> service_account_fixture(opts) |> service_account_oauth_client_fixture(opts)

  def service_account_oauth_client_fixture(%ServiceAccount{} = service, opts) do
    secret = Token.generate(Credential.oauth_secret_prefix())

    client =
      oauth_client_fixture(
        metadata: %{"identity_basis" => "service_account"},
        confidential: true,
        pkce: false,
        redirect_uris: [],
        supported_grant_types: ["client_credentials", "revoke"],
        access_token_ttl: 900
      )

    credential =
      Repo.insert!(%Credential{
        account_id: service.account_id,
        service_account_id: service.id,
        kind: :oauth_client,
        oauth_client_id: client.id,
        name: opts[:key_name] || "Test client",
        scopes: opts[:scopes] || ["api:read", "api:write", "mcp:read", "mcp:write"],
        secret_prefix: Token.shown(secret),
        secret_hash: Token.hash(secret),
        expires_at: opts[:expires_at],
        created_by_user_id: Ecto.UUID.generate()
      })

    {credential, secret}
  end

  @doc """
  The raw access token of a service account's OAuth client.

      token = service_account_access_token_fixture(service)
      token = service_account_access_token_fixture(service, scopes: ["api:read"])
      token = service_account_access_token_fixture(service, resource: Oauth.account_mcp_url(slug))

  Takes the options of `service_account_oauth_client_fixture/2`, plus
  `:resource` (default the JSON API). The token gets every scope of the client
  that fits the resource.
  """
  @spec service_account_access_token_fixture(ServiceAccount.t() | Account.t(), keyword()) ::
          String.t()
  def service_account_access_token_fixture(service_or_account, opts \\ []) do
    {credential, _secret} = service_account_oauth_client_fixture(service_or_account, opts)
    resource = opts[:resource] || Oauth.api_url()
    allowed = if resource == Oauth.api_url(), do: Oauth.api_scopes(), else: Oauth.mcp_scopes()
    scope = credential.scopes |> Enum.filter(&(&1 in allowed)) |> Enum.join(" ")

    {:ok, %{access_token: token}} = ServiceTokens.issue(credential, resource, scope)

    token
  end

  @doc """
  The raw access token of a person who signed in with OAuth.

      token = oauth_access_token_fixture(user)
      token = oauth_access_token_fixture(user, scopes: ["api:read"])
      token = oauth_access_token_fixture(user, resource: Oauth.account_mcp_url(account.slug))

  On `/api/v1` send it with the `X-Goodbase-Account: <slug>` header. Takes the
  options of `oauth_access_fixture/2`, which also returns the rows.
  """
  @spec oauth_access_token_fixture(User.t(), keyword()) :: String.t()
  def oauth_access_token_fixture(user, opts \\ []), do: oauth_access_fixture(user, opts).token

  @doc """
  Like `oauth_access_token_fixture/2`, returning `%{token, row, client, grant}`.
  `grant` is `nil` for a resource other than the JSON API.

  Options:

    * `:resource` - default `GoodBase.Oauth.api_url/0`
    * `:scopes` - default read and write for the resource
    * `:expires_in` - seconds, default 3600; negative makes an expired token
    * `:client` - a stored client, default a new one
  """
  @spec oauth_access_fixture(User.t(), keyword()) :: %{
          token: String.t(),
          row: TokenResource.t(),
          client: Client.t(),
          grant: struct() | nil
        }
  def oauth_access_fixture(%User{} = user, opts \\ []) do
    resource = opts[:resource] || Oauth.api_url()
    api? = resource == Oauth.api_url()
    channel = if api?, do: "api", else: "mcp"
    scopes = opts[:scopes] || ["#{channel}:read", "#{channel}:write"]
    client = opts[:client] || oauth_client_fixture()

    grant =
      if api?,
        do:
          Repo.insert!(%GrantLifecycle{
            user_id: user.id,
            client_id: client.id,
            resource: resource,
            scopes: Enum.sort(Enum.uniq(scopes))
          })

    token =
      Repo.insert!(%Boruta.Ecto.Token{
        type: "access_token",
        value: Base.encode16(:crypto.strong_rand_bytes(32)),
        client_id: client.id,
        sub: user.id,
        scope: Enum.join(scopes, " "),
        expires_at: System.system_time(:second) + Keyword.get(opts, :expires_in, 3600)
      })

    Repo.update_all(from(t in TokenResource, where: t.id == ^token.id),
      set: [
        resource: resource,
        api_grant_id: grant && grant.id,
        api_grant_generation: grant && grant.generation
      ]
    )

    %{
      token: token.value,
      row: Repo.get!(TokenResource, token.id),
      client: client,
      grant: grant
    }
  end

  @doc """
  A stored public OAuth client. `attrs` overrides fields of
  `Boruta.Ecto.Client`, such as `metadata: %{"identity_basis" => "dcr"}`. Its
  signing keys are placeholders, so it cannot issue ID tokens.
  """
  @spec oauth_client_fixture(keyword()) :: Client.t()
  def oauth_client_fixture(attrs \\ []) do
    %Client{
      name: "Test client",
      secret: Base.encode16(:crypto.strong_rand_bytes(32)),
      redirect_uris: ["http://localhost:4002/callback"],
      supported_grant_types: ["authorization_code", "refresh_token"],
      pkce: true,
      public_key: "unused",
      private_key: "unused",
      access_token_ttl: 3600,
      authorization_code_ttl: 60,
      id_token_ttl: 3600,
      refresh_token_ttl: 86_400
    }
    |> struct!(attrs)
    |> Repo.insert!()
  end
end
