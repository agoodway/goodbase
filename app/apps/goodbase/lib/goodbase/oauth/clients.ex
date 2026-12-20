defmodule GoodBase.Oauth.Clients do
  @moduledoc """
  OAuth client lookup: pre-registered records, CIMD URLs, then DCR identities.
  """

  import Ecto.Query

  alias Boruta.Ecto.Client
  alias Boruta.Ecto.Clients, as: BorutaClients
  alias Boruta.Oauth.Client, as: OauthClient
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Consent
  alias GoodBase.Oauth.Lifetimes
  alias GoodBase.Oauth.MetadataCache
  alias GoodBase.Oauth.MetadataDocument
  alias GoodBase.Repo

  @doc "Fetch a stored client by UUID or HTTPS client identifier."
  @spec get(String.t()) :: Client.t() | nil
  def get(client_id) when is_binary(client_id) do
    case Ecto.UUID.cast(client_id) do
      {:ok, id} -> Repo.get(Client, id)
      :error -> get_by_identifier(client_id)
    end
  end

  @doc """
  Resolve a client a person can sign in to, with its identity basis. A service
  account's client is `{:error, :invalid_client}`.
  """
  @spec resolve(String.t()) :: {:ok, Client.t(), atom()} | {:error, atom()}
  def resolve(client_id) when is_binary(client_id) do
    case get(client_id) do
      %Client{} = client -> resolve_stored(client_id, client)
      nil -> resolve_missing(client_id)
    end
  end

  defp resolve_stored(client_id, client) do
    case identity_basis(client) do
      :service_account -> {:error, :invalid_client}
      :cimd -> resolve_cimd(metadata_client_id(client) || client_id)
      basis -> {:ok, client, basis}
    end
  end

  @doc "Identity basis recorded on the client metadata or inferred from config."
  @spec identity_basis(Client.t()) :: atom()
  def identity_basis(%Client{id: id, metadata: metadata}) do
    cond do
      metadata_basis(metadata) == "service_account" -> :service_account
      id == Oauth.client_id() -> :shared_loopback
      metadata_basis(metadata) == "cimd" -> :cimd
      metadata_basis(metadata) == "dcr" -> :dcr
      true -> :preregistered
    end
  end

  @doc """
  Persist a CIMD client from a validated metadata document.

  Only the redirect URIs `GoodBase.Oauth.cimd_redirect_uri?/1` accepts are
  kept. A document with none is `{:error, :invalid_document}`, and a stored
  client is then left as it was.
  """
  @spec upsert_cimd_client(String.t(), map()) :: {:ok, Client.t()} | {:error, atom()}
  def upsert_cimd_client(client_id, document) when is_binary(client_id) and is_map(document) do
    case {cimd_redirects(document), get_by_identifier(client_id)} do
      {[], _client} -> {:error, :invalid_document}
      {_redirects, %Client{} = client} -> update_cimd_client(client, document)
      {_redirects, nil} -> insert_cimd_client(client_id, document)
    end
  end

  defp resolve_missing(client_id) do
    if https_client_id?(client_id) do
      resolve_cimd(client_id)
    else
      {:error, :invalid_client}
    end
  end

  defp resolve_cimd(client_id) do
    case MetadataCache.fetch(client_id, &MetadataDocument.fetch/1) do
      {:ok, document} -> persist_cimd(client_id, document)
      {:error, reason} -> {:error, reason}
    end
  end

  defp persist_cimd(client_id, document) do
    case upsert_cimd_client(client_id, document) do
      {:ok, client} -> {:ok, client, :cimd}
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert_cimd_client(client_id, document) do
    changeset =
      %Client{}
      |> Client.create_changeset(
        Map.merge(cimd_attrs(client_id, document), Lifetimes.client_attrs())
      )
      |> Ecto.Changeset.unique_constraint(:metadata,
        name: :oauth_clients_metadata_client_id_index
      )

    case Repo.insert(changeset) do
      {:ok, client} -> {:ok, client}
      {:error, _} -> existing_cimd_client(client_id)
    end
  rescue
    Ecto.ConstraintError -> existing_cimd_client(client_id)
  end

  defp existing_cimd_client(client_id) do
    case get_by_identifier(client_id) do
      %Client{} = client -> {:ok, client}
      nil -> {:error, :invalid_client}
    end
  end

  defp update_cimd_client(client, document) do
    if identity_basis(client) == :cimd do
      apply_cimd_document(client, document)
    else
      {:ok, client}
    end
  end

  defp apply_cimd_document(client, document) do
    redirects = cimd_redirects(document)

    client
    |> Ecto.Changeset.change(%{name: cimd_name(document), redirect_uris: redirects})
    |> Repo.update()
    |> persist_cimd_document(client, redirects)
  end

  defp persist_cimd_document({:ok, updated}, previous, redirects) do
    invalidate_cache(updated.id)

    if added_redirects?(previous.redirect_uris, redirects) do
      Consent.revoke_for_client(updated.id)
    end

    {:ok, updated}
  end

  defp persist_cimd_document({:error, _}, _previous, _redirects), do: {:error, :invalid_client}

  defp added_redirects?(previous, current) when is_list(previous) and is_list(current) do
    not MapSet.subset?(MapSet.new(current), MapSet.new(previous))
  end

  @doc """
  Drops a client from Boruta's cache after its row changed. Release tasks run
  without Boruta started, so there is no cache to clear there.
  """
  @spec invalidate_cache(String.t()) :: :ok
  def invalidate_cache(id) do
    if Process.whereis(Boruta.Cache), do: BorutaClients.invalidate(%OauthClient{id: id})
    :ok
  end

  defp cimd_attrs(client_id, document) do
    %{
      name: cimd_name(document),
      confidential: false,
      pkce: true,
      public_refresh_token: true,
      public_revoke: true,
      redirect_uris: cimd_redirects(document),
      authorize_scope: false,
      supported_grant_types: Oauth.public_grant_types(),
      metadata: %{"identity_basis" => "cimd", "client_id" => client_id}
    }
  end

  defp get_by_identifier(client_id) do
    Repo.one(
      from c in Client,
        where: fragment("? ->> 'client_id' = ?", c.metadata, ^client_id),
        limit: 1
    )
  end

  defp https_client_id?(client_id) do
    match?(
      %URI{scheme: "https", host: host, fragment: nil, userinfo: nil}
      when is_binary(host) and host != "",
      URI.parse(client_id)
    )
  end

  defp metadata_basis(%{"identity_basis" => basis}) when is_binary(basis), do: basis
  defp metadata_basis(_), do: nil

  defp metadata_client_id(%Client{metadata: %{"client_id" => client_id}})
       when is_binary(client_id),
       do: client_id

  defp metadata_client_id(_client), do: nil

  defp cimd_name(%{"client_name" => name}) when is_binary(name) and name != "", do: name
  defp cimd_name(_), do: "MCP metadata client"

  defp cimd_redirects(%{"redirect_uris" => uris}) when is_list(uris) do
    Enum.filter(uris, &Oauth.cimd_redirect_uri?/1)
  end

  defp cimd_redirects(_), do: []
end
