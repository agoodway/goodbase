defmodule GoodBase.Oauth.Grants do
  @moduledoc """
  The OAuth clients a member connected to one account's MCP endpoint, and
  revoking them.

  A client counts as connected when the member remembered consent for it on
  the account's MCP URL, or it holds a live token for that URL: an access
  token that has not expired, or a refresh token that was not revoked.
  """

  import Ecto.Query

  alias Boruta.Ecto.Client
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Audit
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Consent
  alias GoodBase.Repo

  @type grant :: %{
          client_id: String.t(),
          client_name: String.t(),
          scopes: [String.t()],
          connected_at: DateTime.t()
        }

  @doc "The clients the scope's member connected to the scope's account, newest first."
  @spec list(Scope.t()) :: [grant()]
  def list(%Scope{service_account: s, execution: e}) when not is_nil(s) or not is_nil(e),
    do: []

  def list(%Scope{user: user, account: account}) do
    list_for_resource(user, Oauth.account_mcp_url(account.slug), Oauth.mcp_scopes(), "MCP client")
  end

  @doc "The API OAuth clients connected by `user` for `/api/v1`, newest first."
  @spec list_api(User.t() | Scope.t()) :: [grant()]
  def list_api(%Scope{service_account: s, execution: e}) when not is_nil(s) or not is_nil(e),
    do: []

  def list_api(%Scope{user: user}), do: list_api(user)

  def list_api(%User{} = user) do
    list_for_resource(user, Oauth.api_url(), Oauth.api_scopes(), "Connected app")
  end

  defp list_for_resource(user, resource, allowed_scopes, default_name) do
    consents =
      Repo.all(
        from c in Consent,
          where: c.user_id == ^user.id and c.resource == ^resource,
          select: {c.client_id, c.scopes, c.updated_at}
      )

    pairs =
      if resource == Oauth.api_url(),
        do: Oauth.GrantLifecycle.live_pairs(user.id),
        else: live_tokens(user.id, resource)

    tokens =
      Repo.all(
        from t in pairs,
          select: {type(t.client_id, :string), t.scope, t.inserted_at}
      )

    (Enum.map(consents, &consent_entry/1) ++ Enum.map(tokens, &token_entry/1))
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(&merge_entries(&1, allowed_scopes))
    |> with_client_names(default_name)
    |> Enum.sort_by(& &1.connected_at, {:desc, DateTime})
  end

  @doc """
  Disconnects `client_id` from the scope's account for the scope's member:
  deletes the remembered consent and revokes every access and refresh token
  the client holds for the account's MCP URL, so its next call fails. Other
  accounts and other members keep their grants. Records `oauth_grant.revoked`
  in the audit log.

  Returns `{:error, :not_found}` when the client holds nothing to revoke.
  """
  @spec revoke(Scope.t(), String.t()) :: :ok | {:error, :not_found}
  def revoke(%Scope{service_account: s, execution: e}, _client_id)
      when not is_nil(s) or not is_nil(e),
      do: {:error, :not_found}

  def revoke(%Scope{account: account} = scope, client_id) when is_binary(client_id) do
    revoke_for_resource(scope, client_id, Oauth.account_mcp_url(account.slug))
  end

  @doc """
  Disconnects `client_id` from `/api/v1` for the scope's user: deletes the
  remembered consent and revokes every access and refresh token bound to
  `Oauth.api_url/0`. Records `oauth_grant.revoked` in the audit log.

  Returns `{:error, :not_found}` when the client holds nothing to revoke.
  """
  @spec revoke_api(Scope.t(), String.t()) :: :ok | {:error, :not_found}
  def revoke_api(%Scope{service_account: s, execution: e}, _client_id)
      when not is_nil(s) or not is_nil(e),
      do: {:error, :not_found}

  def revoke_api(%Scope{} = scope, client_id) when is_binary(client_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(client_id),
         {:ok, :ok} <- Oauth.GrantLifecycle.reduce(scope, uuid, []) do
      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  defp revoke_for_resource(scope, client_id, resource) do
    with {:ok, uuid} <- Ecto.UUID.cast(client_id),
         {:ok, :ok} <- Repo.transact(fn -> revoke_all(scope, client_id, uuid, resource) end) do
      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  defp revoke_all(%Scope{user: user} = scope, client_id, uuid, resource) do
    {consents, _} =
      Repo.delete_all(
        from c in Consent,
          where: c.user_id == ^user.id and c.client_id == ^client_id,
          where: c.resource == ^resource
      )

    tokens =
      Repo.all(
        from t in live_tokens(user.id, resource),
          where: t.client_id == type(^uuid, :binary_id),
          select: t.value
      )

    Enum.each(tokens, &revoke_token(&1, uuid))

    if consents + length(tokens) > 0 do
      {:ok,
       Audit.log(scope, "oauth_grant.revoked", {"oauth_client", client_id},
         metadata: %{"resource" => resource}
       )}
    else
      {:error, :not_found}
    end
  end

  # Boruta caches access tokens, so revoke through its adapter, which drops
  # the cached copy; an update to the row alone would leave it valid.
  defp revoke_token(value, client_id) do
    token = %Boruta.Oauth.Token{
      type: "access_token",
      client: %Boruta.Oauth.Client{id: client_id},
      value: value
    }

    adapter = Boruta.Config.access_tokens()
    {:ok, _} = adapter.revoke(token)
    {:ok, _} = adapter.revoke_refresh_token(token)
  end

  defp live_tokens(user_id, resource) do
    now = System.system_time(:second)

    from t in "oauth_tokens",
      join: c in "oauth_clients",
      on: c.id == t.client_id,
      where: t.type == "access_token" and t.sub == ^user_id and t.resource == ^resource,
      where: is_nil(t.revoked_at),
      where:
        t.expires_at > ^now or
          (not is_nil(t.refresh_token) and is_nil(t.refresh_token_revoked_at) and
             fragment(
               "FLOOR(EXTRACT(EPOCH FROM (? AT TIME ZONE 'UTC'))) + ? > ?",
               t.inserted_at,
               c.refresh_token_ttl,
               ^now
             ))
  end

  defp consent_entry({client_id, scopes, at}), do: {client_id, scopes, at}

  defp token_entry({client_id, scope, at}),
    do:
      {client_id, String.split(scope || "", " ", trim: true), DateTime.from_naive!(at, "Etc/UTC")}

  defp merge_entries({client_id, entries}, allowed_scopes) do
    %{
      client_id: client_id,
      scopes:
        entries
        |> Enum.flat_map(&elem(&1, 1))
        |> Enum.filter(&(&1 in allowed_scopes))
        |> Enum.uniq()
        |> Enum.sort(),
      connected_at:
        entries |> Enum.map(&DateTime.truncate(elem(&1, 2), :second)) |> Enum.max(DateTime)
    }
  end

  defp with_client_names(grants, default_name) do
    ids = for %{client_id: id} <- grants, {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid
    names = Repo.all(from c in Client, where: c.id in ^ids, select: {c.id, c.name}) |> Map.new()

    for grant <- grants do
      Map.put(grant, :client_name, names[grant.client_id] || default_name)
    end
  end
end
