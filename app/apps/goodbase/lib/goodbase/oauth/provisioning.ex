defmodule GoodBase.Oauth.Provisioning do
  @moduledoc """
  Idempotent OAuth scope and client provisioning used by seeds, releases and
  tests. Does nothing when OAuth is disabled
  (`config :goodbase, GoodBase.Oauth, enabled: false`).
  """

  alias Boruta.Ecto.Client
  alias Boruta.Ecto.Scope
  alias GoodBase.MCP
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Clients
  alias GoodBase.Oauth.Consent
  alias GoodBase.Oauth.Lifetimes
  alias GoodBase.Repo

  @doc "Configured public scope labels."
  @spec scope_labels() :: map()
  def scope_labels, do: Oauth.ScopeCatalog.labels()

  @doc "Configured client credentials grants."
  @spec confidential_clients() :: [map()]
  def confidential_clients,
    do: Keyword.get(Application.get_env(:goodbase, Oauth, []), :confidential_clients, [])

  @doc "Checks the authenticated machine against the current resource and scope allowlist."
  @spec machine_grant?(String.t(), String.t() | nil, String.t() | nil) :: boolean()
  def machine_grant?(id, resource, scope) do
    with {:ok, key} when is_atom(key) and key != :admin <- Oauth.fetch_resource(resource),
         {:ok, names} <- Oauth.granted_scopes(scope, key) do
      Enum.any?(confidential_clients(), fn client ->
        client.id == id and client.resource == resource and names -- client.scopes == []
      end)
    else
      _ -> false
    end
  end

  defp ensure_confidential_clients do
    Enum.reduce_while(confidential_clients(), :ok, fn spec, :ok ->
      case ensure_machine(spec) do
        :ok -> {:cont, :ok}
        _ -> {:halt, {:error, "invalid or conflicting confidential client configuration"}}
      end
    end)
  end

  defp ensure_machine(%{id: id, resource: url, scopes: [_ | _] = scopes} = spec) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         true <- Map.get(spec, :grant_types, ["client_credentials"]) == ["client_credentials"],
         true <- machine_grant?(id, url, Enum.join(scopes, " ")),
         secret when is_binary(secret) and secret != "" <- secret(spec) do
      attrs = %{
        id: id,
        name: Map.get(spec, :name, "Machine client"),
        secret: secret,
        confidential: true,
        pkce: false,
        public_refresh_token: false,
        public_revoke: false,
        redirect_uris: [],
        authorize_scope: true,
        authorized_scopes: Enum.map(scopes, &%{name: &1}),
        supported_grant_types: ["client_credentials"],
        token_endpoint_auth_methods: ["client_secret_basic", "client_secret_post"],
        metadata: %{
          "identity_basis" => "preregistered",
          "role" => "machine",
          "resource" => url,
          "scopes" => scopes
        }
      }

      save_machine(Repo.get(Client, id), attrs)
    end
  end

  defp ensure_machine(_), do: :error

  defp save_machine(nil, attrs) do
    with {:ok, _} <- insert_client(attrs), do: :ok
  end

  defp save_machine(client, attrs) do
    fields = [
      :confidential,
      :secret,
      :metadata,
      :supported_grant_types,
      :authorize_scope,
      :token_endpoint_auth_methods
    ]

    if Map.take(client, fields) == Map.take(attrs, fields), do: :ok, else: :error
  end

  defp secret(%{secret_env: var}), do: System.get_env(var)
  defp secret(%{secret: {:env, var}}), do: System.get_env(var)
  defp secret(spec), do: Map.get(spec, :secret)

  @doc """
  Ensure configured OAuth scopes and required application clients exist, and
  that existing clients have the configured token lifetimes.

  When OAuth is disabled, returns `:ok` at once, without validating the
  configuration or touching the database.
  """
  @spec provision() :: :ok | {:error, String.t()}
  def provision do
    if Oauth.enabled?(), do: do_provision(), else: :ok
  end

  defp do_provision do
    with :ok <- Lifetimes.validate(),
         :ok <- ensure_scopes(),
         :ok <- ensure_introspection_client(),
         :ok <- ensure_public_clients(Oauth.spa_clients(), &insert_or_keep_spa_client/1),
         :ok <- ensure_public_clients(Oauth.native_clients(), &insert_or_keep_native_client/1),
         :ok <- ensure_confidential_clients(),
         :ok <- maybe_ensure_local_clients() do
      Lifetimes.reconcile()
    end
  end

  @doc "Insert the development loopback client when it is missing."
  @spec ensure_local_client() :: {:ok, Client.t()} | {:error, String.t()}
  def ensure_local_client do
    _ = ensure_scopes()
    insert_or_keep_local_client()
  end

  @doc "Insert the development SPA public client when it is missing."
  @spec ensure_dev_spa_client() :: {:ok, Client.t()} | {:error, String.t()}
  def ensure_dev_spa_client do
    _ = ensure_scopes()

    insert_or_keep_spa_client(%{
      id: Oauth.spa_client_id(),
      name: "GoodBase Web (dev)",
      redirect_uris: [Oauth.spa_redirect_uri()],
      skip_consent: false
    })
  end

  defp ensure_scopes do
    Enum.each(Oauth.scopes(), &ensure_scope/1)
    :ok
  end

  defp ensure_scope(name) do
    case Repo.get_by(Scope, name: name) do
      nil ->
        %Scope{}
        |> Scope.changeset(%{
          name: name,
          public: true,
          label: Map.get(scope_labels(), name, name)
        })
        |> Repo.insert!()

      %Scope{} ->
        :ok
    end
  end

  defp ensure_introspection_client do
    oauth = Application.fetch_env!(:goodbase, GoodBase.Oauth)
    client_id = Keyword.get(oauth, :introspection_client_id)
    secret = Keyword.get(oauth, :introspection_client_secret)

    cond do
      present?(client_id) and Ecto.UUID.cast(client_id) == :error ->
        {:error, "OAUTH_INTROSPECTION_CLIENT_ID must be a UUID, got: #{inspect(client_id)}"}

      present?(client_id) and present?(secret) ->
        insert_or_keep_introspection_client(client_id, secret)

      present?(client_id) or present?(secret) ->
        {:error,
         "set both OAUTH_INTROSPECTION_CLIENT_ID and OAUTH_INTROSPECTION_CLIENT_SECRET, or neither"}

      true ->
        :ok
    end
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

    with {:ok, _} <- insert_client(attrs), do: :ok
  end

  defp ensure_public_clients(specs, insert_or_keep) do
    Enum.reduce_while(specs, :ok, fn spec, :ok ->
      case insert_or_keep.(spec) do
        {:ok, _client} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp insert_or_keep_spa_client(spec) when is_map(spec) do
    id = Map.get(spec, :id) || Map.get(spec, "id")
    name = Map.get(spec, :name) || Map.get(spec, "name") || "SPA client"
    redirect_uris = Map.get(spec, :redirect_uris) || Map.get(spec, "redirect_uris") || []
    skip_consent = Map.get(spec, :skip_consent, Map.get(spec, "skip_consent", false)) == true

    with {:ok, uuid} <- cast_spa_uuid(id),
         :ok <- validate_spa_redirects(uuid, redirect_uris) do
      attrs = spa_client_attrs(uuid, name, redirect_uris, skip_consent)

      case Repo.get(Client, uuid) do
        nil -> insert_client(attrs)
        %Client{} = client -> keep_spa_client(client, attrs)
      end
    end
  end

  defp insert_or_keep_spa_client(other),
    do: {:error, "spa_clients entry must be a map, got: #{inspect(other)}"}

  defp cast_spa_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "SPA client id must be a UUID, got: #{inspect(id)}"}
    end
  end

  defp cast_spa_uuid(id), do: {:error, "SPA client id must be a UUID, got: #{inspect(id)}"}

  defp validate_spa_redirects(id, uris) when is_list(uris) and uris != [] do
    if Enum.all?(uris, &(Oauth.https_redirect_uri?(&1) or Oauth.loopback_http?(&1))),
      do: :ok,
      else: {:error, "SPA client #{id} redirect_uris must be https or loopback http URIs"}
  end

  defp validate_spa_redirects(id, _),
    do: {:error, "SPA client #{id} must configure at least one redirect_uri"}

  defp spa_client_attrs(id, name, redirect_uris, skip_consent) do
    %{
      id: id,
      name: name,
      confidential: false,
      pkce: true,
      public_refresh_token: true,
      public_revoke: true,
      redirect_uris: redirect_uris,
      authorize_scope: false,
      supported_grant_types: Oauth.public_grant_types(),
      metadata: %{
        "identity_basis" => "preregistered",
        "role" => "spa",
        "skip_consent" => skip_consent
      }
    }
  end

  defp insert_or_keep_native_client(%{id: id, name: name, redirect_uris: [uri]})
       when is_binary(name) and name != "" do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         true <- id != Oauth.client_id() and Oauth.native_redirect_uri?(uri) do
      attrs = %{
        id: id,
        name: name,
        confidential: false,
        pkce: true,
        public_refresh_token: true,
        public_revoke: true,
        authorize_scope: false,
        supported_grant_types: ["authorization_code", "refresh_token", "revoke"],
        metadata: %{
          "identity_basis" => "preregistered",
          "role" => "native",
          "skip_consent" => false
        }
      }

      client = Repo.get(Client, id)

      cond do
        is_nil(client) ->
          # Boruta's URI validator requires a host. RFC 8252 §7.1 forbids one,
          # so set the validated callback on the struct before casting the other fields.
          insert_client(attrs, %Client{redirect_uris: [uri]})

        client.redirect_uris == [uri] and Map.take(client, Map.keys(attrs)) == attrs ->
          {:ok, client}

        true ->
          {:error, "native OAuth client #{id} conflicts with configuration; not overwriting"}
      end
    else
      _ -> {:error, "native client requires a distinct UUID and a private-use redirect URI"}
    end
  end

  defp insert_or_keep_native_client(_),
    do: {:error, "native_clients entry requires id, name and exactly one redirect URI"}

  defp insert_client(attrs, client \\ %Client{}) do
    attrs = Map.merge(attrs, Lifetimes.client_attrs())

    case client |> Client.create_changeset(attrs) |> Repo.insert() do
      {:ok, client} -> {:ok, client}
      {:error, changeset} -> {:error, inspect(changeset.errors)}
    end
  end

  defp keep_spa_client(client, attrs) do
    if reconcilable_spa_client?(client) do
      reconcile_spa_client(client, attrs)
    else
      {:error,
       "SPA OAuth client #{client.id} conflicts with required SPA configuration; not overwriting"}
    end
  end

  defp reconcilable_spa_client?(%Client{metadata: metadata} = client) do
    client.confidential == false and
      client.pkce == true and
      metadata_role(client) == "spa" and
      is_map(metadata) and
      metadata["identity_basis"] == "preregistered" and
      Oauth.identity_basis(client) == :preregistered
  end

  defp reconcile_spa_client(client, attrs) do
    merged_metadata = Map.merge(client.metadata || %{}, attrs.metadata)

    changeset =
      Ecto.Changeset.change(client, %{
        name: attrs.name,
        redirect_uris: attrs.redirect_uris,
        pkce: attrs.pkce,
        public_refresh_token: attrs.public_refresh_token,
        public_revoke: attrs.public_revoke,
        metadata: merged_metadata
      })

    if changeset.changes == %{} do
      {:ok, client}
    else
      case Repo.update(changeset) do
        {:ok, updated} ->
          Clients.invalidate_cache(updated.id)

          if added_redirects?(client.redirect_uris, updated.redirect_uris) do
            Consent.revoke_for_client(updated.id)
          end

          {:ok, updated}

        {:error, changeset} ->
          {:error, inspect(changeset.errors)}
      end
    end
  end

  defp added_redirects?(previous, current) when is_list(previous) and is_list(current) do
    not MapSet.subset?(MapSet.new(current), MapSet.new(previous))
  end

  defp added_redirects?(_, _), do: false

  defp maybe_ensure_local_clients do
    if Oauth.provision_local_client?() do
      with {:ok, _} <- ensure_dev_spa_client(),
           :ok <- maybe_ensure_mcp_local_client() do
        :ok
      end
    else
      :ok
    end
  end

  defp maybe_ensure_mcp_local_client do
    if MCP.enabled?() do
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
        insert_client(attrs)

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
