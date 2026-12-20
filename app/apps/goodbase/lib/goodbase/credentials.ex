defmodule GoodBase.Credentials do
  @moduledoc """
  Turns a bearer token into an authenticated caller, for every transport.

  Three kinds of token are accepted: a service account API key, an admin API
  key and an OAuth access token of a person or a service account. The answer
  depends only on the database. A token cached by the OAuth library never
  authenticates on its own, so a revoked token stops working at once on every
  node.

  `authenticate_bearer/2` says who is calling and which scopes the credential
  was granted. The caller still checks those scopes and the permission of the
  action (`GoodBase.Authorization.Rule`).
  """

  alias Boruta.Ecto.Client
  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, AdminApiKey, Scope, User}
  alias GoodBase.Credentials.Token
  alias GoodBase.MCP.Policy
  alias GoodBase.Oauth
  alias GoodBase.Oauth.{GrantLifecycle, TokenResource}
  alias GoodBase.Repo
  alias GoodBase.ServiceAccounts
  alias GoodBase.ServiceAccounts.{Credential, Credentials}

  @typedoc """
  An authenticated caller.

    * `scope` - a loaded account scope for a service account, and a scope
      holding only the user for an admin key or a human OAuth token. For those
      the caller resolves the account.
    * `scopes` - the granted OAuth scope names.
    * `credential` - `id`, `kind` (`:api_key`, `:oauth_client`,
      `:admin_api_key` or `:human_oauth`), `name`, `oauth_client_id`,
      `scopes`, `expires_at` (a `DateTime`) and `last_used_at`. The `id` of a
      human OAuth credential is its API grant, or `nil` for a token without
      one. For an OAuth token, `scopes` and `expires_at` are the token's.
    * `oauth_info` - for OAuth tokens: `client_id`, `sub`, `api_grant_id`,
      `api_grant_generation`, `resource`, `expires_at` and `proof`, the grant
      snapshot `GrantLifecycle.verify/2` takes. A service account's token has
      no `sub`, grant or `proof`.
  """
  @type auth :: %{
          kind: :service_api_key | :service_oauth | :human_oauth | :admin_api_key,
          scope: Scope.t(),
          scopes: [String.t()],
          credential: map(),
          oauth_info: map() | nil,
          admin_api_key: AdminApiKey.t() | nil
        }

  @typedoc """
  Why a token was refused. `:account_inactive` also covers a suspended service
  account. `:unavailable` means the database could not answer, so the token may
  be good: report a temporary failure, never an invalid token.
  """
  @type auth_error ::
          :invalid_token
          | :token_revoked
          | :token_expired
          | :account_inactive
          | :account_mismatch
          | :user_unconfirmed
          | :forbidden_credential_kind
          | :unavailable

  @credential_fields [
    :id,
    :kind,
    :name,
    :oauth_client_id,
    :scopes,
    :expires_at,
    :last_used_at
  ]

  @prefix_format ~r/\A[A-Za-z0-9_]+_\z/

  @doc """
  Checks the token prefixes and the permissions offered to service accounts.

  Each prefix must be letters, digits and underscores ending in `_`, and none
  may equal or start another, since the prefix decides how a token is checked.
  """
  @spec validate!() :: :ok
  def validate! do
    prefixes = prefixes()

    for prefix <- prefixes,
        not (is_binary(prefix) and Regex.match?(@prefix_format, prefix)) do
      raise ArgumentError,
            "a token prefix must be letters, digits and underscores ending in \"_\", " <>
              "got: #{inspect(prefix)}"
    end

    for {a, i} <- Enum.with_index(prefixes),
        {b, j} <- Enum.with_index(prefixes),
        i != j,
        String.starts_with?(a, b) do
      raise ArgumentError, "token prefixes #{inspect(a)} and #{inspect(b)} overlap"
    end

    ServiceAccounts.validate_permissions!()
  end

  @doc "The configured prefixes of secrets this app issues outside OAuth tokens."
  @spec prefixes() :: [String.t()]
  def prefixes,
    do: [Credential.api_key_prefix(), Credential.oauth_secret_prefix(), AdminApiKey.prefix()]

  @doc "Replaces every secret this app issues with `replacement` in `text`."
  @spec scrub(String.t(), String.t()) :: String.t()
  def scrub(text, replacement), do: Token.scrub(text, prefixes(), replacement)

  @doc """
  Authenticates a bearer token.

  ## Options

    * `:channel` - `:api` or `:mcp`. Required.
    * `:resource` - the resource URL an OAuth token must be bound to. An OAuth
      token is refused without it.
    * `:account` - the account of the request. A service account of another
      account is `:account_mismatch`.
    * `:allow_admin_key` - default `false`.
    * `:allow_service_account`, `:allow_human_oauth` - default `true`.
    * `:touch` - default `true`. Pass `false` when more checks follow, then
      call `touch/1` once they pass.
  """
  @spec authenticate_bearer(String.t(), keyword()) :: {:ok, auth()} | {:error, auth_error()}
  def authenticate_bearer(token, opts) when is_binary(token) do
    channel = Keyword.fetch!(opts, :channel)

    unless channel in [:api, :mcp],
      do: raise(ArgumentError, ":channel must be :api or :mcp, got: #{inspect(channel)}")

    with {:ok, auth} <- authenticate(token, channel, opts) do
      if Keyword.get(opts, :touch, true), do: touch(auth)
      {:ok, auth}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  defp authenticate(token, channel, opts) do
    cond do
      Credentials.api_key_format?(token) ->
        with :ok <- allow(opts, :allow_service_account, true), do: service_key(token, opts)

      AdminApiKey.token_format?(token) ->
        with :ok <- allow(opts, :allow_admin_key, false), do: admin_key(token)

      true ->
        oauth(token, channel, opts)
    end
  end

  defp allow(opts, key, default) do
    if Keyword.get(opts, key, default), do: :ok, else: {:error, :forbidden_credential_kind}
  end

  defp service_key(token, opts) do
    with {:ok, credential, service, account} <- Credentials.verify_api_key(token),
         :ok <- same_account(account, opts[:account]),
         {:ok, scope} <- load_service(service, account, credential) do
      {:ok,
       %{
         kind: :service_api_key,
         scope: scope,
         scopes: credential.scopes,
         credential: Map.take(credential, @credential_fields),
         oauth_info: nil,
         admin_api_key: nil
       }}
    end
  end

  defp load_service(service, account, credential) do
    with {:error, :unauthorized} <- Credentials.load_scope(service, account, credential),
         do: {:error, :invalid_token}
  end

  defp same_account(_, nil), do: :ok
  defp same_account(%Account{id: id}, %Account{id: id}), do: :ok
  defp same_account(_, _), do: {:error, :account_mismatch}

  defp admin_key(token) do
    with {:ok, key} <- Accounts.verify_admin_key(token) do
      {:ok,
       %{
         kind: :admin_api_key,
         scope: Scope.for_admin_api_key(key.admin_user, key),
         scopes: key.scopes,
         credential:
           key
           |> Map.take([:id, :name, :scopes, :expires_at, :last_used_at])
           |> Map.merge(%{kind: :admin_api_key, oauth_client_id: nil}),
         oauth_info: nil,
         admin_api_key: key
       }}
    end
  end

  defp oauth(token, channel, opts) do
    with true <- Oauth.enabled?(),
         # PostgreSQL raises on such text, which would read as an outage.
         true <- String.valid?(token) and not String.contains?(token, <<0>>),
         %TokenResource{type: "access_token"} = row <- TokenResource.get_by_value(token),
         %Client{} = client <- Repo.get(Client, row.client_id),
         # A service account's client never falls through to the human rules.
         service? = Oauth.identity_basis(client) == :service_account,
         kind = if(service?, do: :allow_service_account, else: :allow_human_oauth),
         :ok <- allow(opts, kind, true),
         :ok <- current(row),
         :ok <- bound(row, opts[:resource]) do
      if service?, do: service_token(row, channel, opts), else: human(row, client, channel)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_token}
    end
  end

  defp current(%{revoked_at: at}) when not is_nil(at), do: {:error, :token_revoked}

  defp current(%{expires_at: at}) when is_integer(at) do
    if at > System.system_time(:second), do: :ok, else: {:error, :token_expired}
  end

  defp current(_), do: {:error, :token_expired}

  defp bound(%{resource: resource}, resource) when is_binary(resource), do: :ok
  defp bound(_, _), do: {:error, :invalid_token}

  defp service_token(row, channel, opts) do
    with {:ok, credential, service, account} <- Credentials.verify_oauth_client(row.client_id),
         :ok <- same_account(account, opts[:account]),
         true <- is_nil(row.sub) and row.resource == service_resource(channel, account),
         [_ | _] = scopes <- live_scopes(row.scope, credential),
         # The scope carries what this token may do, not all its client may ask for.
         credential = %{credential | scopes: scopes},
         {:ok, scope} <- load_service(service, account, credential) do
      expires_at = DateTime.from_unix!(row.expires_at)

      {:ok,
       %{
         kind: :service_oauth,
         scope: scope,
         scopes: scopes,
         credential:
           credential |> Map.take(@credential_fields) |> Map.put(:expires_at, expires_at),
         oauth_info: oauth_info(row, expires_at, nil),
         admin_api_key: nil
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_token}
    end
  end

  defp service_resource(:api, _account), do: Oauth.api_url()
  defp service_resource(:mcp, account), do: Oauth.account_mcp_url(account.slug)

  defp live_scopes(scope, credential) do
    for name <- String.split(scope || "", " ", trim: true), name in credential.scopes, do: name
  end

  defp oauth_info(row, expires_at, proof) do
    %{
      client_id: row.client_id,
      sub: row.sub,
      api_grant_id: row.api_grant_id,
      api_grant_generation: row.api_grant_generation,
      resource: row.resource,
      expires_at: expires_at,
      proof: proof
    }
  end

  defp human(row, client, channel) do
    with {:ok, scopes, proof} <- grant(row, channel),
         {:ok, _} <- Ecto.UUID.cast(row.sub),
         %User{} = user <- Accounts.get_user(row.sub),
         {:confirmed, true} <- {:confirmed, not is_nil(user.confirmed_at)} do
      expires_at = DateTime.from_unix!(row.expires_at)

      {:ok,
       %{
         kind: :human_oauth,
         scope: Scope.for_user(user),
         scopes: scopes,
         credential: %{
           id: row.api_grant_id,
           kind: :human_oauth,
           name: client.name,
           oauth_client_id: client.id,
           scopes: scopes,
           expires_at: expires_at,
           last_used_at: nil
         },
         oauth_info: oauth_info(row, expires_at, proof),
         admin_api_key: nil
       }}
    else
      {:confirmed, false} -> {:error, :user_unconfirmed}
      {:error, :unavailable} = error -> error
      _ -> {:error, :invalid_token}
    end
  end

  # The joined grant query also requires a confirmed owner, so name that case first.
  defp grant(row, :api) do
    if row.resource == Oauth.api_url() do
      token = %{
        sub: row.sub,
        client: %{id: row.client_id},
        expires_at: row.expires_at,
        scope: row.scope
      }

      with false <- unconfirmed?(row.sub),
           {:ok, proof} <- GrantLifecycle.authenticate_access(row.value, token) do
        {:ok, proof.scopes, proof}
      else
        true -> {:confirmed, false}
        error -> error
      end
    else
      with {:ok, key} when is_atom(key) and key != :admin <- Oauth.fetch_resource(row.resource),
           {:ok, scopes} <- Oauth.granted_scopes(row.scope, key) do
        {:ok, scopes, nil}
      end
    end
  end

  defp grant(row, :mcp) do
    case Oauth.fetch_resource(row.resource) do
      {:ok, {:account, _}} -> {:ok, Policy.granted(row.scope), nil}
      {:ok, :admin} -> {:ok, Policy.granted(row.scope), nil}
      _ -> {:error, :invalid_token}
    end
  end

  defp unconfirmed?(sub),
    do: match?(%User{confirmed_at: nil}, is_binary(sub) && Accounts.get_user(sub))

  @doc """
  Records that a service account credential or admin key was used, at most once
  a minute each. Does nothing for a human OAuth token.
  """
  @spec touch(auth()) :: :ok
  def touch(%{kind: :admin_api_key, admin_api_key: key}), do: Accounts.touch_admin_key(key)

  def touch(%{kind: kind, credential: credential})
      when kind in [:service_api_key, :service_oauth],
      do: Credentials.touch(credential)

  def touch(%{kind: :human_oauth}), do: :ok
end
