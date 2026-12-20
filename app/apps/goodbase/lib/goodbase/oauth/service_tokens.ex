defmodule GoodBase.Oauth.ServiceTokens do
  @moduledoc """
  Access tokens for service accounts: the OAuth `client_credentials` grant.

  The OAuth library takes no part in deciding these requests. It would compare
  secrets in the clear, grant any public scope and add a refresh token. The
  secret, scopes and lifetime come from the client's
  `GoodBase.ServiceAccounts.Credential` instead.

  Every function raises when the database fails. The endpoints turn that into
  `temporarily_unavailable`.
  """

  alias Boruta.Ecto.Client
  alias Boruta.Oauth.Client, as: OauthClient
  alias GoodBase.Accounts.Account
  alias GoodBase.{Authorization, MCP, Oauth, Repo, StorableText}
  alias GoodBase.Oauth.{Lifetimes, TokenResource}
  alias GoodBase.ServiceAccounts.{Credential, Credentials}

  @type issued :: %{access_token: String.t(), expires_in: pos_integer(), scope: String.t()}

  @doc """
  The canonical id of a client this module answers for: a service account's
  client, or one that does not exist, so that both are refused alike. `:error`
  for every other client.
  """
  @spec client_id(term()) :: {:ok, Ecto.UUID.t()} | :error
  def client_id(id) do
    with {:ok, id} <- Ecto.UUID.cast(id) do
      client = Repo.get(Client, id)
      if is_nil(client) or service_client?(client), do: {:ok, id}, else: :error
    end
  end

  @doc "Whether the token or code belongs to a service account's client."
  @spec service_token?(TokenResource.t() | nil) :: boolean()
  def service_token?(%TokenResource{client_id: id}) do
    client = Repo.get(Client, id)
    not is_nil(client) and service_client?(client)
  end

  def service_token?(nil), do: false

  defp service_client?(client), do: Oauth.identity_basis(client) == :service_account

  @doc """
  Checks a client's secret and finds its live credential, to pass to `issue/3`.
  Every refusal is the same error.
  """
  @spec authenticate(term(), term()) :: {:ok, Credential.t()} | {:error, :invalid_client}
  def authenticate(client_id, secret) do
    case Credentials.verify_oauth_client_secret(client_id, secret) do
      {:ok, credential, _service, _account} -> {:ok, credential}
      {:error, _} -> {:error, :invalid_client}
    end
  end

  @doc """
  Issues an access token for `resource`: the JSON API, or the MCP endpoint of
  the service account's own account. `scope` must name at least one scope, each
  valid for the resource and held by the credential. The token never outlives
  the credential, and there is no refresh token.

  Takes a credential from `authenticate/2`; it does not ask for the secret.
  Stopping the credential, the service account or the account takes the lock
  this takes, so no token is issued after a stop.

  Also deletes the client's old expired tokens, so that stopping a client has
  only its recent tokens to revoke.
  """
  @spec issue(Credential.t(), term(), term()) ::
          {:ok, issued()} | {:error, :invalid_client | :invalid_target | :invalid_scope}
  def issue(%Credential{} = credential, resource, scope) do
    with {:ok, issued} <- Repo.transact(fn -> issue_locked(credential, resource, scope) end) do
      # After the commit: two requests that share the row lock must not both update it.
      Credentials.touch(credential)
      {:ok, issued}
    else
      {:error, reason} when reason in [:invalid_target, :invalid_scope] -> {:error, reason}
      _refused -> {:error, :invalid_client}
    end
  end

  defp issue_locked(credential, resource, scope) do
    with :ok <- Authorization.lock_account_for_access(%Account{id: credential.account_id}),
         :ok <- Credentials.lock(credential),
         {:ok, credential, _service, account} <-
           Credentials.verify_oauth_client(credential.oauth_client_id),
         {:ok, target} <- target(resource, account),
         {:ok, names} <- scopes(scope, target, credential),
         {:ok, ttl} <- lifetime(credential) do
      :ok = TokenResource.delete_expired(credential.oauth_client_id)
      {:ok, create(credential.oauth_client_id, resource, Enum.join(names, " "), ttl)}
    end
  end

  defp target(resource, account) do
    cond do
      resource == Oauth.api_url() ->
        {:ok, :api}

      resource == Oauth.account_mcp_url(account.slug) and MCP.enabled_for?(account) ->
        {:ok, {:account, account}}

      true ->
        {:error, :invalid_target}
    end
  end

  defp scopes(scope, target, credential) do
    with {:ok, names} <- Oauth.granted_scopes(scope, target),
         [] <- names -- credential.scopes do
      {:ok, names}
    else
      _ -> {:error, :invalid_scope}
    end
  end

  defp lifetime(credential) do
    ttl = Lifetimes.service_token()

    left =
      if credential.expires_at,
        do: DateTime.diff(credential.expires_at, DateTime.utc_now()),
        else: ttl

    if min(ttl, left) >= 1, do: {:ok, min(ttl, left)}, else: {:error, :invalid_client}
  end

  defp create(client_id, resource, scope, ttl) do
    client = %OauthClient{id: client_id, access_token_ttl: ttl}

    {:ok, token} =
      Boruta.AccessTokensAdapter.create(%{client: client, scope: scope}, refresh_token: false)

    # The library caches the token before this transaction commits. Drop it now,
    # so a rollback cannot leave a token that exists only in the cache.
    TokenResource.invalidate_rows([{token.type, token.value, nil}])
    :ok = TokenResource.stamp_value(token.value, resource)
    %{access_token: token.value, expires_in: ttl, scope: scope}
  end

  @doc """
  Revokes one of the client's own tokens. A token that is unknown or belongs to
  another client is `:ok` too, and stays as it is (RFC 7009).
  """
  @spec revoke(term(), term(), term()) :: :ok | {:error, :invalid_client}
  def revoke(client_id, secret, token) do
    with {:ok, credential} <- authenticate(client_id, secret),
         do: revoke_own(credential.oauth_client_id, token)
  end

  defp revoke_own(client_id, token) do
    if is_binary(token) and StorableText.storable?(token) do
      rows = TokenResource.revoke_value(token, client_id)
      Repo.after_commit(fn -> TokenResource.invalidate_rows(rows) end)
    else
      :ok
    end
  end
end
