defmodule GoodBase.ServiceAccounts.Credentials do
  @moduledoc """
  Credentials that let a service account act from outside the installation.

  Live human members manage them, under the account lock that also guards
  permission changes. A credential acts with the permissions its service
  account holds now, limited to the account's allowed permissions and to
  `GoodBase.ServiceAccounts.external_permissions/0`. Suspending the service
  account or its account pauses its credentials; revoking retires them for good.

  There are two kinds. An API key is sent with every request. An OAuth client
  has an id and a secret, which it exchanges for short-lived access tokens
  (`GoodBase.Oauth.ServiceTokens`).
  """
  import Ecto.Query

  alias Boruta.Ecto.Client
  alias Boruta.Ecto.Clients, as: BorutaClients
  alias Boruta.Ecto.Scope, as: OauthScope
  alias Boruta.Oauth.Client, as: OauthClient
  alias GoodBase.Accounts.{Account, Scope, ServiceAccount}
  alias GoodBase.Accounts.ServiceAccount.Event
  alias GoodBase.{Audit, Authorization, Repo, ServiceAccounts}
  alias GoodBase.Authorization.{Catalog, Execution, Policy}
  alias GoodBase.Credentials.Token
  alias GoodBase.Oauth.{Lifetimes, TokenResource}
  alias GoodBase.ServiceAccounts.Credential

  @denied {:error, :unauthorized}
  @default_limit 25

  @doc """
  Lists a service account's credentials, newest first. Needs
  `service_accounts:view`. Options: `:kind` and `:status`.
  """
  @spec list_credentials(Scope.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, [Credential.t()]} | {:error, term()}
  def list_credentials(scope, service_id, opts \\ []) do
    if valid_filters?(opts) do
      ServiceAccounts.view(scope, fn _ -> matching(scope.account.id, service_id, opts) end)
    else
      {:error, :invalid_options}
    end
  end

  defp matching(account_id, service_id, opts) do
    with {:ok, service} <- fetch_service(account_id, service_id) do
      {:ok,
       Repo.all(
         from c in for_service(service.account_id, service.id),
           where: ^opts,
           order_by: [desc: c.inserted_at, desc: c.id]
       )}
    end
  end

  defp valid_filters?(opts) do
    Keyword.keyword?(opts) and
      Enum.all?(opts, fn
        {:kind, kind} -> kind in [:api_key, :oauth_client]
        {:status, status} -> status in [:active, :revoked]
        _ -> false
      end)
  end

  @doc """
  Creates an API key and returns its token, which cannot be read again.

  `attrs` holds `name`, `scopes` and `expires_at`, all required. Needs
  `service_accounts:manage`, and the caller must hold every permission of the
  service account, since the key lets its holder use them.

  Errors include `:service_account_inactive` for an account that is not active
  and `:credential_limit` once it has the most active credentials allowed: 25,
  or `config :goodbase, GoodBase.ServiceAccounts, max_credentials_per_service:`.
  """
  @spec create_api_key(Scope.t(), Ecto.UUID.t(), map()) ::
          {:ok, Credential.t(), String.t()} | {:error, term()}
  def create_api_key(scope, service_id, attrs) when is_map(attrs) do
    create(scope, service_id, :api_key, Credential.api_key_prefix(), fn credential ->
      credential |> Credential.api_key_changeset(attrs) |> Repo.insert()
    end)
  end

  @doc """
  Creates an OAuth client and returns its secret, which cannot be read again.
  The client's id is the credential's `oauth_client_id`.

  Takes the attributes and returns the errors of `create_api_key/3`, with the
  same rules for the caller, except that `expires_at` is optional.
  """
  @spec create_oauth_client(Scope.t(), Ecto.UUID.t(), map()) ::
          {:ok, Credential.t(), String.t()} | {:error, term()}
  def create_oauth_client(scope, service_id, attrs) when is_map(attrs) do
    client = prepare_client(scope, attrs)

    create(scope, service_id, :oauth_client, Credential.oauth_secret_prefix(), fn credential ->
      changeset = Credential.oauth_client_changeset(credential, attrs)

      with {:ok, _valid} <- Ecto.Changeset.apply_action(changeset, :insert),
           {:ok, client} <- insert_client(client, credential) do
        changeset |> Ecto.Changeset.change(oauth_client_id: client.id) |> Repo.insert()
      end
    end)
  end

  # Building a client generates an RSA key pair, which is too slow to do while
  # the account is locked. It is done only for a request that can succeed;
  # `create/5` still decides.
  defp prepare_client(scope, attrs) do
    changeset = Credential.oauth_client_changeset(%Credential{}, attrs)

    with true <- changeset.valid?,
         {:ok, _} <- Authorization.authorize(scope, "service_accounts:manage") do
      client_changeset(Ecto.Changeset.apply_changes(changeset))
    else
      _ -> nil
    end
  end

  defp client_changeset(%{name: name, scopes: scopes}) do
    # Only provisioned scopes are linked. Boruta would insert a missing one as
    # private, and provisioning keeps the row it finds.
    known = Repo.all(from s in OauthScope, where: s.name in ^scopes, select: %{id: s.id})

    Client.create_changeset(%Client{}, %{
      name: name,
      # Boruta keeps secrets in the clear. The real one is checked against the
      # credential's hash, and nobody ever learns this one.
      secret: Base.encode16(:crypto.strong_rand_bytes(64), case: :lower),
      confidential: true,
      pkce: false,
      public_refresh_token: false,
      public_revoke: false,
      redirect_uris: [],
      access_token_ttl: Lifetimes.service_token(),
      authorize_scope: true,
      authorized_scopes: known,
      supported_grant_types: ["client_credentials", "revoke"],
      token_endpoint_auth_methods: ["client_secret_basic", "client_secret_post"]
    })
  end

  defp insert_client(nil, _credential), do: @denied

  defp insert_client(client, credential) do
    client
    |> Ecto.Changeset.change(
      metadata: %{
        "identity_basis" => "service_account",
        "role" => "service_account",
        "account_id" => credential.account_id,
        "service_account_id" => credential.service_account_id
      }
    )
    |> Repo.insert()
  end

  defp create(scope, service_id, kind, prefix, insert) do
    result =
      ServiceAccounts.manage(scope, fn resolved ->
        with {:ok, service} <- fetch_service(scope.account.id, service_id),
             :ok <- guard_active(service),
             :ok <- guard_held(service, resolved),
             :ok <- guard_limit(service) do
          insert_credential(scope, service, kind, Token.generate(prefix), insert)
        end
      end)

    with {:ok, {credential, secret}} <- result, do: {:ok, credential, secret}
  end

  defp insert_credential(scope, service, kind, secret, insert) do
    credential = %Credential{
      account_id: service.account_id,
      service_account_id: service.id,
      kind: kind,
      created_by_user_id: scope.user.id,
      secret_prefix: Token.shown(secret),
      secret_hash: Token.hash(secret)
    }

    with {:ok, created} <- insert.(credential) do
      record(scope, "created", created)
      {:ok, {created, secret}}
    end
  end

  defp guard_active(%{status: :active}), do: :ok
  defp guard_active(_), do: {:error, :service_account_inactive}

  # Masked permissions count too: the key would regain them with the account.
  # Names that have left the catalog grant nothing.
  defp guard_held(service, resolved) do
    assigned = MapSet.intersection(MapSet.new(service.assigned_permissions), Catalog.names())

    if resolved.owner? or MapSet.subset?(assigned, resolved.granted_permissions),
      do: :ok,
      else: @denied
  end

  defp guard_limit(service) do
    limit =
      Application.get_env(:goodbase, ServiceAccounts, [])[:max_credentials_per_service] ||
        @default_limit

    if Repo.aggregate(usable(service.account_id, service.id), :count) < limit,
      do: :ok,
      else: {:error, :credential_limit}
  end

  @doc """
  Revokes one credential for good. Needs `service_accounts:manage`. Revoking a
  revoked credential returns it unchanged.
  """
  @spec revoke_credential(Scope.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, Credential.t()} | {:error, term()}
  def revoke_credential(scope, service_id, credential_id) do
    ServiceAccounts.manage(scope, fn _ ->
      with {:ok, service} <- fetch_service(scope.account.id, service_id),
           {:ok, credential} <- lock_credential(service, credential_id) do
        revoke_locked(scope, credential)
      end
    end)
  end

  defp revoke_locked(_scope, %{status: :revoked} = credential), do: {:ok, credential}

  defp revoke_locked(scope, credential) do
    with {:ok, revoked} <-
           credential
           |> Ecto.Changeset.change(
             status: :revoked,
             revoked_at: DateTime.utc_now(),
             revoked_by_user_id: scope.user.id
           )
           |> Repo.update() do
      retire_clients(List.wrap(revoked.oauth_client_id))
      record(scope, "revoked", revoked)
      {:ok, revoked}
    end
  end

  defp lock_credential(service, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Credential{} = credential <-
           Repo.one(
             from c in for_service(service.account_id, service.id),
               where: c.id == ^id,
               lock: "FOR UPDATE"
           ) do
      {:ok, credential}
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_service(account_id, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %ServiceAccount{} = service <-
           Repo.get_by(ServiceAccount, account_id: account_id, id: id) do
      {:ok, hd(ServiceAccounts.decorate([service], MapSet.new()))}
    else
      _ -> {:error, :not_found}
    end
  end

  defp record(scope, verb, credential) do
    details = %{
      "credential_id" => credential.id,
      "kind" => to_string(credential.kind),
      "name" => credential.name,
      "scopes" => credential.scopes,
      "secret_prefix" => credential.secret_prefix,
      "expires_at" => credential.expires_at && DateTime.to_iso8601(credential.expires_at)
    }

    details =
      if credential.oauth_client_id,
        do: Map.put(details, "oauth_client_id", credential.oauth_client_id),
        else: details

    event =
      Repo.insert!(%Event{
        account_id: credential.account_id,
        service_account_id: credential.service_account_id,
        actor_id: scope.user.id,
        action: "credential_#{verb}",
        details: details
      })

    Audit.log(
      scope,
      "service_account_credential.#{verb}",
      {"service_account_credential", credential.id},
      metadata:
        Map.merge(details, %{
          "service_account_id" => credential.service_account_id,
          "event_id" => event.id
        })
    )
  end

  @doc "Whether the value has the shape of a service account API key."
  @spec api_key_format?(term()) :: boolean()
  def api_key_format?(token), do: Token.format?(token, Credential.api_key_prefix())

  @doc """
  Finds the live credential for an API key, with its service account and
  account. A suspended service account or account is `:account_inactive`.
  Raises when the database fails; `GoodBase.Credentials.authenticate_bearer/2`
  turns that into `:unavailable`.
  """
  @spec verify_api_key(String.t()) ::
          {:ok, Credential.t(), ServiceAccount.t(), Account.t()}
          | {:error, GoodBase.Credentials.auth_error()}
  def verify_api_key(token) do
    with true <- api_key_format?(token),
         {_, _, _} = found <-
           Repo.one(
             from [c, s, a] in with_owner(),
               where: c.secret_hash == ^Token.hash(token) and c.kind == :api_key
           ) do
      live(found)
    else
      _ -> {:error, :invalid_token}
    end
  end

  @doc """
  Finds the live credential behind an OAuth client, as `verify_api_key/1` does
  for a key. A client without a credential is `:invalid_token`.
  """
  @spec verify_oauth_client(term()) ::
          {:ok, Credential.t(), ServiceAccount.t(), Account.t()}
          | {:error, GoodBase.Credentials.auth_error()}
  def verify_oauth_client(client_id) do
    case find_oauth_client(client_id) do
      nil -> {:error, :invalid_token}
      found -> live(found)
    end
  end

  @doc """
  Like `verify_oauth_client/1`, for a client that presents its secret. A wrong
  secret and an unknown client are both `:invalid_token`.
  """
  @spec verify_oauth_client_secret(term(), term()) ::
          {:ok, Credential.t(), ServiceAccount.t(), Account.t()}
          | {:error, GoodBase.Credentials.auth_error()}
  def verify_oauth_client_secret(client_id, secret) when is_binary(secret) do
    found = find_oauth_client(client_id)
    # Compare even when there is no client, so both refusals do the same work.
    expected = if found, do: elem(found, 0).secret_hash, else: Token.hash("")

    if Plug.Crypto.secure_compare(Token.hash(secret), expected) and not is_nil(found),
      do: live(found),
      else: {:error, :invalid_token}
  end

  def verify_oauth_client_secret(_, _), do: {:error, :invalid_token}

  defp find_oauth_client(client_id) do
    with {:ok, id} <- Ecto.UUID.cast(client_id) do
      Repo.one(
        from [c, s, a] in with_owner(),
          where: c.oauth_client_id == ^id and c.kind == :oauth_client
      )
    else
      :error -> nil
    end
  end

  defp live({credential, service, account}) do
    with :ok <- state(credential, service, account), do: {:ok, credential, service, account}
  end

  defp with_owner do
    from c in Credential,
      join: s in ServiceAccount,
      on: s.account_id == c.account_id and s.id == c.service_account_id,
      join: a in Account,
      on: a.id == c.account_id,
      select: {c, s, a}
  end

  defp state(credential, service, account) do
    cond do
      credential.status != :active or service.status == :revoked -> {:error, :token_revoked}
      not Credential.active?(credential) -> {:error, :token_expired}
      service.status != :active or account.status != :active -> {:error, :account_inactive}
      true -> :ok
    end
  end

  @doc """
  Loads the scope a verified credential acts with, and runs the service scope
  loaders. The permissions are the service account's own, limited to what the
  account allows and to `GoodBase.ServiceAccounts.external_permissions/0`.
  """
  @spec load_scope(ServiceAccount.t(), Account.t(), Credential.t()) ::
          {:ok, Scope.t()} | {:error, :unauthorized}
  def load_scope(
        %ServiceAccount{id: service_id, account_id: account_id} = service,
        %Account{id: account_id} = account,
        %Credential{service_account_id: service_id, account_id: account_id} = credential
      ) do
    case state(credential, service, account) do
      :ok ->
        scope = %Scope{
          account: account,
          service_account: service,
          service_credential: Map.take(credential, [:kind, :id, :oauth_client_id, :scopes])
        }

        {:ok, scope |> Map.merge(authority(service)) |> ServiceAccounts.apply_loaders()}

      _ ->
        @denied
    end
  end

  def load_scope(_, _, _), do: @denied

  defp authority(service) do
    allowed = Authorization.allowed_permissions(service.account_id)

    permissions =
      ServiceAccounts.permissions_within(
        service,
        MapSet.intersection(allowed, ServiceAccounts.external_permissions())
      )

    %{
      owner?: false,
      permissions: permissions,
      granted_permissions: permissions,
      allowed_permissions: allowed
    }
  end

  @doc """
  Rechecks a service credential scope against the database: the credential, its
  service account and account are live, the permission is held now, the
  resource is in the same account, and every policy agrees.
  """
  @spec authorize(Scope.t(), String.t(), term()) ::
          {:ok, Authorization.resolved()} | {:error, :unauthorized}
  def authorize(scope, permission, resource) do
    with {:ok, live, resolved} <- reload(scope),
         true <- MapSet.member?(live.permissions, permission),
         true <- Execution.same_account?(resource, live.account.id),
         :ok <- Policy.check(live, permission, resource) do
      {:ok, resolved}
    else
      _ -> @denied
    end
  end

  @doc "Rechecks that the scope's credential is live, without asking for a permission."
  @spec verify_scope(Scope.t()) :: {:ok, Authorization.resolved()} | {:error, :unauthorized}
  def verify_scope(scope) do
    with {:ok, _live, resolved} <- reload(scope), do: {:ok, resolved}
  end

  defp reload(scope) do
    with true <- Scope.external_service?(scope),
         {credential, service, account} <- Repo.one(bound(scope)),
         :ok <- state(credential, service, account) do
      authority = authority(service)
      live = scope |> Map.merge(authority) |> Map.merge(%{service_account: service})
      {:ok, %{live | account: account}, Map.put(authority, :account_user, nil)}
    else
      _ -> @denied
    end
  end

  defp bound(%Scope{
         service_credential: %{id: id},
         service_account: %{id: service_id},
         account: %{id: account_id}
       }) do
    from [c, s, a] in with_owner(),
      where: c.id == ^id and s.id == ^service_id and a.id == ^account_id
  end

  @doc """
  Locks a credential's row, or the one a scope acts with, `FOR SHARE`, so
  revoking it waits for this write or this write sees the revocation. Take the
  account lock first.
  """
  @spec lock(Scope.t() | Credential.t()) :: :ok | {:error, :unauthorized}
  def lock(%Scope{service_credential: credential}), do: lock(credential)

  def lock(%{id: id}) do
    query =
      from c in Credential,
        where: c.id == ^id and c.status == :active,
        lock: "FOR SHARE",
        select: c.id

    if Repo.one(query), do: :ok, else: @denied
  end

  @doc "Records that a credential was just used, at most once a minute."
  @spec touch(%{:id => Ecto.UUID.t(), optional(atom()) => term()}) :: :ok
  def touch(%{id: id} = credential) do
    now = DateTime.utc_now()
    stale = DateTime.add(now, -60)
    last = Map.get(credential, :last_used_at)

    if is_nil(last) or DateTime.before?(last, stale) do
      Repo.update_all(
        from(c in Credential,
          where: c.id == ^id and (is_nil(c.last_used_at) or c.last_used_at < ^stale)
        ),
        set: [last_used_at: now]
      )
    end

    :ok
  end

  @doc "Whether the service account has a credential that is neither revoked nor expired."
  @spec active_credentials?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def active_credentials?(account_id, service_id),
    do: Repo.exists?(usable(account_id, service_id))

  @doc """
  Revokes every active credential of a service account and retires its OAuth
  clients and their tokens. Returns the ids of those clients. The caller
  authorizes the change.
  """
  @spec revoke_all_for_service(Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t() | nil) ::
          {:ok, [Ecto.UUID.t()]}
  def revoke_all_for_service(account_id, service_id, actor_id) do
    Repo.transact(fn ->
      clients = client_ids(for_service(account_id, service_id))
      now = DateTime.utc_now()

      Repo.update_all(
        from(c in for_service(account_id, service_id), where: c.status == :active),
        set: [status: :revoked, revoked_at: now, revoked_by_user_id: actor_id, updated_at: now]
      )

      retire_clients(clients)
      {:ok, clients}
    end)
  end

  defp retire_clients([]), do: :ok

  defp retire_clients(ids) do
    Repo.update_all(from(c in Client, where: c.id in ^ids), set: [supported_grant_types: []])
    invalidate_oauth_tokens_for_clients(ids)
    forget_clients(ids)
  end

  @doc "The OAuth clients that belong to one service account."
  @spec oauth_client_ids(Ecto.UUID.t(), Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def oauth_client_ids(account_id, service_id),
    do: client_ids(for_service(account_id, service_id))

  @doc "The OAuth clients that belong to any service account of an account."
  @spec oauth_client_ids(Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def oauth_client_ids(account_id),
    do: client_ids(from c in Credential, where: c.account_id == ^account_id)

  @doc """
  Revokes the live tokens of these OAuth clients. Cached copies are dropped
  once the surrounding transaction commits, so no reader can cache them again
  from rows that are not revoked yet.
  """
  @spec invalidate_oauth_tokens_for_clients([Ecto.UUID.t()]) :: :ok
  def invalidate_oauth_tokens_for_clients(ids) do
    rows = TokenResource.revoke_for_clients(ids)
    Repo.after_commit(fn -> TokenResource.invalidate_rows(rows) end)
  end

  @doc """
  Deletes the OAuth clients of an account's service accounts with their tokens.
  Nothing ties a client to its account once the account row is gone, so call
  this inside the deletion. Returns the ids of the deleted clients.
  """
  @spec cleanup_account_oauth_clients(Ecto.UUID.t()) :: {:ok, [Ecto.UUID.t()]}
  def cleanup_account_oauth_clients(account_id) do
    Repo.transact(fn ->
      ids = oauth_client_ids(account_id)
      delete_clients(ids)
      {:ok, ids}
    end)
  end

  defp delete_clients([]), do: :ok

  defp delete_clients(ids) do
    rows = TokenResource.delete_for_clients(ids)
    Repo.delete_all(from c in Client, where: c.id in ^ids)
    Repo.after_commit(fn -> TokenResource.invalidate_rows(rows) end)
    forget_clients(ids)
  end

  defp forget_clients(ids) do
    Repo.after_commit(fn ->
      Enum.each(ids, &BorutaClients.invalidate(%OauthClient{id: &1}))
    end)
  end

  defp for_service(account_id, service_id) do
    from c in Credential,
      where: c.account_id == ^account_id and c.service_account_id == ^service_id
  end

  defp usable(account_id, service_id) do
    from c in for_service(account_id, service_id),
      where: c.status == :active,
      where: is_nil(c.expires_at) or c.expires_at > ^DateTime.utc_now()
  end

  defp client_ids(query) do
    Repo.all(
      from c in query,
        where: not is_nil(c.oauth_client_id),
        order_by: c.oauth_client_id,
        select: c.oauth_client_id
    )
  end
end
