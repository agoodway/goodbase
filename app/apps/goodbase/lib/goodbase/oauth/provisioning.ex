defmodule GoodBase.Oauth.Provisioning do
  @moduledoc """
  Idempotent OAuth scope and client provisioning used by seeds, releases and
  tests. Does nothing when the MCP feature is disabled
  (`config :goodbase, GoodBase.MCP, enabled: false`).
  """

  alias Boruta.Ecto.Client
  alias Boruta.Ecto.Scope
  alias GoodBase.Oauth
  alias GoodBase.Repo

  @scope_labels %{
    "mcp:read" => "MCP read",
    "mcp:write" => "MCP write"
  }

  @doc """
  Ensure configured MCP scopes and required application clients exist.

  When the MCP feature is disabled, returns `:ok` at once, without validating
  the configuration or touching the database.
  """
  @spec provision() :: :ok | {:error, String.t()}
  def provision do
    if GoodBase.MCP.enabled?(), do: do_provision(), else: :ok
  end

  defp do_provision do
    with :ok <- ensure_scopes(),
         :ok <- ensure_introspection_client(),
         :ok <- maybe_ensure_local_client() do
      :ok
    end
  end

  @doc "Insert the development loopback client when it is missing."
  @spec ensure_local_client() :: {:ok, Client.t()} | {:error, String.t()}
  def ensure_local_client do
    _ = ensure_scopes()
    insert_or_keep_local_client()
  end

  defp ensure_scopes do
    Enum.each(Oauth.scopes(), &ensure_scope/1)
    :ok
  end

  defp ensure_scope(name) do
    case Repo.get_by(Scope, name: name) do
      nil ->
        %Scope{}
        |> Scope.changeset(%{name: name, public: true, label: Map.get(@scope_labels, name, name)})
        |> Repo.insert!()

      %Scope{} ->
        :ok
    end
  end

  # The credentials are optional unless `require_introspection_client` is
  # set (prod, in runtime.exs) and the issuer is HTTPS. A client id is a
  # primary key, so it must be a UUID.
  defp ensure_introspection_client do
    oauth = Application.fetch_env!(:goodbase, GoodBase.Oauth)
    client_id = Keyword.get(oauth, :introspection_client_id)
    secret = Keyword.get(oauth, :introspection_client_secret)

    cond do
      present?(client_id) and Ecto.UUID.cast(client_id) == :error ->
        {:error, "OAUTH_INTROSPECTION_CLIENT_ID must be a UUID, got: #{inspect(client_id)}"}

      present?(client_id) and present?(secret) ->
        insert_or_keep_introspection_client(client_id, secret)

      introspection_client_required?(oauth) ->
        {:error,
         "HTTPS issuer requires OAUTH_INTROSPECTION_CLIENT_ID and OAUTH_INTROSPECTION_CLIENT_SECRET"}

      true ->
        :ok
    end
  end

  defp introspection_client_required?(oauth) do
    Keyword.get(oauth, :require_introspection_client, false) == true and Oauth.https_issuer?()
  end

  defp insert_or_keep_introspection_client(client_id, secret) do
    case uuid_client(client_id) do
      nil -> insert_introspection_client(client_id, secret)
      client -> keep_introspection_client(client, secret)
    end
  end

  defp keep_introspection_client(client, secret) do
    if compatible_introspection_client?(client, secret) do
      :ok
    else
      {:error,
       "introspection client #{client.id} exists but does not match required confidential introspect configuration; not overwriting"}
    end
  end

  defp compatible_introspection_client?(client, secret) do
    client.confidential == true and client.secret == secret and
      "introspect" in List.wrap(client.supported_grant_types) and
      "client_secret_basic" in List.wrap(client.token_endpoint_auth_methods) and
      metadata_role(client) == "introspection"
  end

  defp metadata_role(%Client{metadata: %{"role" => role}}) when is_binary(role), do: role
  defp metadata_role(_), do: nil

  defp insert_introspection_client(client_id, secret) do
    attrs = %{
      id: client_id,
      name: "MCP introspection client",
      secret: secret,
      confidential: true,
      pkce: false,
      public_refresh_token: false,
      public_revoke: false,
      redirect_uris: ["http://127.0.0.1/introspect"],
      authorize_scope: false,
      supported_grant_types: ["introspect"],
      token_endpoint_auth_methods: ["client_secret_basic", "client_secret_post"],
      metadata: %{"identity_basis" => "preregistered", "role" => "introspection"}
    }

    case %Client{} |> Client.create_changeset(attrs) |> Repo.insert() do
      {:ok, _} -> :ok
      {:error, changeset} -> {:error, inspect(changeset.errors)}
    end
  end

  defp maybe_ensure_local_client do
    if Oauth.provision_local_client?() do
      case ensure_local_client() do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp insert_or_keep_local_client do
    attrs = local_client_attrs()

    case Repo.get(Client, Oauth.client_id()) do
      nil ->
        {:ok, %Client{} |> Client.create_changeset(attrs) |> Repo.insert!()}

      %Client{} = client ->
        keep_or_conflict(client, attrs)
    end
  end

  defp keep_or_conflict(client, attrs) do
    if compatible_local_client?(client, attrs) do
      {:ok, client}
    else
      {:error,
       "local OAuth client #{client.id} conflicts with required development metadata; not overwriting"}
    end
  end

  defp compatible_local_client?(client, attrs) do
    client.confidential == false and client.pkce == true and
      client.redirect_uris == attrs.redirect_uris
  end

  defp local_client_attrs do
    %{
      id: Oauth.client_id(),
      name: "Local MCP public client",
      confidential: false,
      pkce: true,
      public_refresh_token: true,
      public_revoke: true,
      redirect_uris: [Oauth.redirect_uri()],
      authorize_scope: false,
      supported_grant_types: Oauth.public_grant_types(),
      metadata: %{"identity_basis" => "shared_loopback"}
    }
  end

  defp uuid_client(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(Client, uuid)
      :error -> nil
    end
  end

  defp present?(value) when is_binary(value), do: value != ""
  defp present?(_), do: false
end
