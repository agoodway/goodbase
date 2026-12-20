defmodule GoodBase.Oauth do
  @moduledoc """
  Local OAuth configuration, DCR allowlist, and seed helpers.
  """

  alias Boruta.Ecto.Client
  alias GoodBase.AccountContext
  alias GoodBase.Accounts.Account
  alias GoodBase.MCP
  alias GoodBase.MCP.Policy
  alias GoodBase.Oauth.Clients
  alias GoodBase.Oauth.Provisioning
  alias GoodBase.Oauth.Registration
  alias GoodBase.Oauth.ResourceCatalog
  alias GoodBase.Oauth.ScopeCatalog

  @public_grant_types ["authorization_code", "refresh_token", "revoke", "introspect"]

  @loopback_hosts MapSet.new(["127.0.0.1", "localhost", "::1"])
  @authorize_param_keys ~w(response_type client_id redirect_uri state scope code_challenge code_challenge_method nonce resource)

  @doc "Whether the OAuth authorization server is enabled. Defaults to `true`."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(oauth_env(), :enabled, true) == true

  @doc "Configured issuer URL."
  @spec issuer() :: String.t()
  def issuer, do: Keyword.fetch!(oauth_env(), :issuer)

  @doc "True when the configured issuer is HTTPS with a host."
  @spec https_issuer?() :: boolean()
  def https_issuer? do
    match?(
      %URI{scheme: "https", host: host} when is_binary(host) and host != "",
      URI.parse(issuer())
    )
  end

  @doc "Canonical API resource URL (`/api/v1`)."
  @spec api_url() :: String.t()
  def api_url, do: issuer() <> "/api/v1"

  @doc "Canonical MCP resource URL for an account slug."
  @spec account_mcp_url(String.t()) :: String.t()
  def account_mcp_url(slug) when is_binary(slug) do
    issuer() <> "/accounts/" <> slug <> "/mcp"
  end

  @doc "Canonical MCP resource URL for the superadmin endpoint (`/admin/mcp`)."
  @spec admin_mcp_url() :: String.t()
  def admin_mcp_url, do: issuer() <> "/admin/mcp"

  @doc "Seeded public loopback client redirect URI."
  @spec redirect_uri() :: String.t()
  def redirect_uri, do: Keyword.fetch!(oauth_env(), :redirect_uri)

  @doc "Seeded public loopback client id."
  @spec client_id() :: String.t()
  def client_id, do: Keyword.fetch!(oauth_env(), :client_id)

  @doc "Seeded development SPA public client id."
  @spec spa_client_id() :: String.t()
  def spa_client_id,
    do: Keyword.get(oauth_env(), :spa_client_id, "22222222-2222-4222-8222-222222222222")

  @doc "Seeded development SPA public client redirect URI."
  @spec spa_redirect_uri() :: String.t()
  def spa_redirect_uri,
    do: Keyword.get(oauth_env(), :spa_redirect_uri, "http://localhost:3000/auth/callback")

  @doc "Declaratively configured first-party SPA public clients."
  @spec spa_clients() :: [map()]
  def spa_clients, do: Keyword.get(oauth_env(), :spa_clients, [])

  @doc "First-party native clients, including the iOS starter only in local development and tests."
  @spec native_clients() :: [map()]
  def native_clients do
    config = oauth_env()
    clients = Keyword.get(config, :native_clients, [])

    if provision_local_client?(),
      do: List.wrap(config[:dev_native_client]) ++ clients,
      else: clients
  end

  @doc """
  True when `client` is a pre-registered first-party SPA client.
  """
  @spec spa_client?(Client.t() | nil) :: boolean()
  def spa_client?(%Client{metadata: %{"role" => "spa"}} = client) do
    identity_basis(client) == :preregistered
  end

  def spa_client?(_), do: false

  @doc """
  True when a first-party pre-registered SPA client may skip the consent screen
  on `/api/v1`. Never honored for DCR, CIMD, or shared loopback clients.
  """
  @spec skip_consent?(Client.t() | nil, String.t() | nil) :: boolean()
  def skip_consent?(%Client{metadata: %{"skip_consent" => true}} = client, resource) do
    identity_basis(client) == :preregistered and
      (resource == api_url() or match?(%{skip_consent?: true}, ResourceCatalog.find(resource)))
  end

  def skip_consent?(_, _), do: false

  @doc "Supported OAuth scopes for `/api/v1`."
  @spec api_scopes() :: [String.t()]
  def api_scopes, do: ScopeCatalog.names(:api)

  @doc "Supported OAuth scopes for MCP (`GoodBase.MCP.Policy.scopes/0`)."
  @spec mcp_scopes() :: [String.t()]
  def mcp_scopes, do: Policy.scopes()

  @doc "Supported installation-wide OAuth scopes across enabled channels."
  @spec scopes() :: [String.t()]
  def scopes do
    if MCP.enabled?(), do: api_scopes() ++ Policy.scopes(), else: api_scopes()
  end

  @doc "Supported OAuth scopes for a resolved resource target."
  @spec scopes_for_resource(atom() | {:account, Account.t()}) :: [String.t()]
  def scopes_for_resource(:api), do: api_scopes()
  def scopes_for_resource(:admin), do: Policy.scopes()
  def scopes_for_resource({:account, _account}), do: Policy.scopes()

  def scopes_for_resource(key) do
    case ResourceCatalog.get(key) do
      nil -> []
      resource -> resource.scopes
    end
  end

  @doc """
  Parses a space-delimited scope string against `scopes/0`.

  Absent or empty values default to the allowed list. Any unsupported
  member makes the complete request `invalid_scope`.
  """
  @spec parse_scope(String.t() | nil) :: {:ok, [String.t()]} | {:error, :invalid_scope}
  def parse_scope(scope), do: parse_scope_with_allowed(scope, scopes())

  @doc """
  Parses a space-delimited scope string against the allowlist for `target`.
  """
  @spec parse_scope(String.t() | nil, atom() | {:account, Account.t()}) ::
          {:ok, [String.t()]} | {:error, :invalid_scope}
  def parse_scope(scope, target),
    do: parse_scope_with_allowed(scope, scopes_for_resource(target))

  defp parse_scope_with_allowed(scope, allowed) when is_binary(scope) or is_nil(scope) do
    names = String.split(scope || "", " ", trim: true)

    cond do
      names == [] -> {:ok, allowed}
      Enum.any?(names, &(&1 not in allowed)) -> {:error, :invalid_scope}
      true -> {:ok, Enum.uniq(names)}
    end
  end

  defp parse_scope_with_allowed(_, _), do: {:error, :invalid_scope}

  @doc """
  Parses the granted scopes on an issued token for `target`, failing closed
  when `scope` is absent, blank, or contains any unsupported scope.
  """
  @spec granted_scopes(String.t() | nil, atom() | {:account, Account.t()}) ::
          {:ok, [String.t()]} | {:error, :invalid_scope}
  def granted_scopes(scope, target) when is_binary(scope) do
    allowed = scopes_for_resource(target)
    names = String.split(scope, " ", trim: true)

    cond do
      names == [] -> {:error, :invalid_scope}
      Enum.any?(names, &(&1 not in allowed)) -> {:error, :invalid_scope}
      true -> {:ok, Enum.uniq(names)}
    end
  end

  def granted_scopes(_, _), do: {:error, :invalid_scope}

  @doc "Granted scopes for a valid request, or `[]` when the request is invalid."
  @spec requested_scopes(String.t() | nil) :: [String.t()]
  def requested_scopes(scope) do
    case parse_scope(scope) do
      {:ok, names} -> names
      {:error, :invalid_scope} -> []
    end
  end

  @doc "Granted scopes for a valid request against `target`, or `[]` when invalid."
  @spec requested_scopes(String.t() | nil, atom() | {:account, Account.t()}) :: [
          String.t()
        ]
  def requested_scopes(scope, target) do
    case parse_scope(scope, target) do
      {:ok, names} -> names
      {:error, :invalid_scope} -> []
    end
  end

  @doc "True when `resource` is `/api/v1`, an active account's MCP URL, or (when enabled) `/admin/mcp`."
  @spec valid_resource?(term()) :: boolean()
  def valid_resource?(value) when is_binary(value) do
    match?({:ok, _}, fetch_resource(value))
  end

  def valid_resource?(_), do: false

  @doc """
  Resolves an OAuth resource URL to `:api`, `{:account, account}`, or `:admin`.

  MCP targets are only resolved when `GoodBase.MCP.enabled?/0` (and
  `GoodBase.MCP.admin_enabled?/0` for `:admin`) is true.
  """
  @spec fetch_resource(term()) :: {:ok, atom() | {:account, Account.t()}} | :error
  def fetch_resource(resource) when is_binary(resource) do
    cond do
      resource == api_url() ->
        {:ok, :api}

      MCP.admin_enabled?() and resource == admin_mcp_url() ->
        {:ok, :admin}

      definition = ResourceCatalog.find(resource) ->
        {:ok, definition.key}

      MCP.enabled?() ->
        case fetch_account_resource(resource) do
          {:ok, account} -> {:ok, {:account, account}}
          :error -> :error
        end

      true ->
        :error
    end
  end

  def fetch_resource(_), do: :error

  @doc "Resolves an active account from an exact MCP resource URL."
  @spec fetch_account_resource(term()) :: {:ok, Account.t()} | :error
  def fetch_account_resource(resource) when is_binary(resource) do
    case account_slug_from_resource(resource) do
      {:ok, slug} -> ok_active_account(AccountContext.get_active_account_by_slug(slug))
      :error -> :error
    end
  end

  def fetch_account_resource(_), do: :error

  @doc "Reads an OAuth request parameter from query or body params."
  @spec request_param(Plug.Conn.t(), String.t()) :: String.t() | nil
  def request_param(%Plug.Conn{} = conn, key) when is_binary(key) do
    fetched_param(conn.params, key) || fetched_param(conn.query_params, key) ||
      fetched_param(conn.body_params, key)
  end

  @doc "Query keys persisted on the login/consent session."
  @spec authorize_param_keys() :: [String.t()]
  def authorize_param_keys, do: @authorize_param_keys

  @doc "Looks up a Boruta client by UUID or stored HTTPS client identifier."
  @spec get_client(term()) :: Client.t() | nil
  def get_client(client_id) when is_binary(client_id) do
    Clients.get(client_id)
  end

  def get_client(_), do: nil

  @doc "Resolves a client through pre-registration, CIMD, then stored DCR."
  @spec resolve_client(term()) :: {:ok, Client.t(), atom()} | {:error, atom()}
  def resolve_client(client_id) when is_binary(client_id) do
    Clients.resolve(client_id)
  end

  def resolve_client(_), do: {:error, :invalid_client}

  @doc "Resolve a client (including CIMD fetch) and rewrite `client_id` to the stored UUID."
  @spec bind_resolved_client(Plug.Conn.t()) :: Plug.Conn.t()
  def bind_resolved_client(%Plug.Conn{} = conn), do: bind_client(conn, :resolved)

  @doc "Look up a stored client and rewrite a non-UUID `client_id` to the stored UUID."
  @spec bind_stored_client(Plug.Conn.t()) :: Plug.Conn.t()
  def bind_stored_client(%Plug.Conn{} = conn), do: bind_client(conn, :stored)

  @doc "True when remembered consent is allowed for this client identity."
  @spec unique_identity?(Client.t() | atom()) :: boolean()
  def unique_identity?(basis) when basis in [:preregistered, :cimd, :dcr], do: true
  def unique_identity?(%Client{} = client), do: unique_identity?(identity_basis(client))
  def unique_identity?(_), do: false

  @doc "Client identity basis used for consent reuse."
  @spec identity_basis(Client.t()) :: atom()
  def identity_basis(%Client{} = client), do: Clients.identity_basis(client)

  @doc "RFC 9728 path-inserted metadata URL for `/api/v1`."
  @spec api_protected_resource_metadata_url() :: String.t()
  def api_protected_resource_metadata_url do
    issuer() <> "/.well-known/oauth-protected-resource/api/v1"
  end

  @doc "RFC 9728 path-inserted metadata URL for an account slug."
  @spec protected_resource_metadata_url(String.t()) :: String.t()
  def protected_resource_metadata_url(slug) when is_binary(slug) do
    issuer() <> "/.well-known/oauth-protected-resource/accounts/" <> slug <> "/mcp"
  end

  @doc "RFC 9728 path-inserted metadata URL for the superadmin MCP endpoint."
  @spec admin_protected_resource_metadata_url() :: String.t()
  def admin_protected_resource_metadata_url do
    issuer() <> "/.well-known/oauth-protected-resource/admin/mcp"
  end

  @doc "Dynamic client registration endpoint."
  @spec registration_endpoint() :: String.t()
  def registration_endpoint, do: issuer() <> "/oauth/register"

  @doc """
  Issuer of an account's authorization server: the account's MCP URL.

  Its authorize and token endpoints bind every request to that URL, so a
  client that omits the RFC 8707 `resource` parameter still gets a token for
  this account only.
  """
  @spec account_issuer(String.t()) :: String.t()
  def account_issuer(slug) when is_binary(slug), do: account_mcp_url(slug)

  @doc "Issuer of the admin MCP authorization server: the `/admin/mcp` URL."
  @spec admin_issuer() :: String.t()
  def admin_issuer, do: admin_mcp_url()

  @doc "RFC 9728 protected-resource metadata for `/api/v1`."
  @spec api_protected_resource_metadata() :: map()
  def api_protected_resource_metadata do
    %{
      "resource" => api_url(),
      "authorization_servers" => [issuer()],
      "scopes_supported" => api_scopes(),
      "bearer_methods_supported" => ["header"]
    }
  end

  @doc "RFC 9728 protected-resource metadata for an account slug."
  @spec protected_resource_metadata(String.t()) :: map()
  def protected_resource_metadata(slug) when is_binary(slug) do
    %{
      "resource" => account_mcp_url(slug),
      "authorization_servers" => [account_issuer(slug)],
      "scopes_supported" => mcp_scopes(),
      "bearer_methods_supported" => ["header"]
    }
  end

  @doc "RFC 9728 protected-resource metadata for the superadmin MCP endpoint."
  @spec admin_protected_resource_metadata() :: map()
  def admin_protected_resource_metadata do
    %{
      "resource" => admin_mcp_url(),
      "authorization_servers" => [admin_issuer()],
      "scopes_supported" => mcp_scopes(),
      "bearer_methods_supported" => ["header"]
    }
  end

  @doc """
  RFC 8414 authorization-server metadata: the installation-wide server, or
  with a slug the account's server (`account_issuer/1`), whose authorize and
  token endpoints are account-scoped.
  """
  @spec authorization_server_metadata() :: map()
  def authorization_server_metadata,
    do: authorization_server_metadata(issuer(), issuer(), scopes(), ["client_credentials"])

  @spec authorization_server_metadata(String.t()) :: map()
  def authorization_server_metadata(slug) when is_binary(slug) do
    authorization_server_metadata(
      account_issuer(slug),
      issuer() <> "/accounts/" <> slug,
      mcp_scopes(),
      ["client_credentials"]
    )
  end

  @doc "RFC 8414 authorization-server metadata for the superadmin MCP server."
  @spec admin_authorization_server_metadata() :: map()
  def admin_authorization_server_metadata do
    authorization_server_metadata(admin_issuer(), issuer() <> "/admin", mcp_scopes(), [])
  end

  defp authorization_server_metadata(issuer, endpoint_base, supported_scopes, machine_grants) do
    %{
      "issuer" => issuer,
      "authorization_endpoint" => endpoint_base <> "/oauth/authorize",
      "token_endpoint" => endpoint_base <> "/oauth/token",
      "registration_endpoint" => registration_endpoint(),
      "introspection_endpoint" => issuer() <> "/oauth/introspect",
      "revocation_endpoint" => issuer() <> "/oauth/revoke",
      "response_types_supported" => ["code"],
      "grant_types_supported" => ["authorization_code", "refresh_token"] ++ machine_grants,
      "code_challenge_methods_supported" => ["S256"],
      "token_endpoint_auth_methods_supported" => [
        "none",
        "client_secret_post",
        "client_secret_basic"
      ],
      "scopes_supported" => supported_scopes,
      "client_id_metadata_document_supported" => true,
      "authorization_response_iss_parameter_supported" => true
    }
  end

  @doc """
  Binds a request on a resource-scoped OAuth endpoint (`/accounts/:account_slug/oauth/*`
  or `/admin/oauth/*`) to that endpoint's MCP URL: sets `resource` when absent,
  and assigns `:oauth_invalid_target` when the request names another resource
  or admin MCP is disabled. Leaves requests on `/oauth/*` unchanged.
  """
  @spec bind_resource(Plug.Conn.t()) :: Plug.Conn.t()
  def bind_resource(%Plug.Conn{path_params: %{"account_slug" => slug}} = conn)
      when is_binary(slug) do
    bind_expected_resource(conn, account_mcp_url(slug))
  end

  def bind_resource(%Plug.Conn{private: %{oauth_target: :admin}} = conn) do
    if MCP.admin_enabled?() do
      bind_expected_resource(conn, admin_mcp_url())
    else
      Plug.Conn.assign(conn, :oauth_invalid_target, true)
    end
  end

  def bind_resource(%Plug.Conn{private: %{oauth_target: key}} = conn) when key != :api do
    case ResourceCatalog.get(key) do
      nil -> Plug.Conn.assign(conn, :oauth_invalid_target, true)
      resource -> bind_expected_resource(conn, issuer() <> resource.path)
    end
  end

  def bind_resource(%Plug.Conn{} = conn), do: conn

  defp bind_expected_resource(conn, resource) do
    case request_param(conn, "resource") do
      absent when absent in [nil, ""] -> replace_param(conn, "resource", resource)
      ^resource -> conn
      _other -> Plug.Conn.assign(conn, :oauth_invalid_target, true)
    end
  end

  @doc "Issuer of the authorization server whose endpoint `conn` reached."
  @spec request_issuer(Plug.Conn.t()) :: String.t()
  def request_issuer(%Plug.Conn{path_params: %{"account_slug" => slug}}) when is_binary(slug),
    do: account_issuer(slug)

  def request_issuer(%Plug.Conn{private: %{oauth_target: :admin}}), do: admin_issuer()
  def request_issuer(%Plug.Conn{}), do: issuer()

  @doc "Adds the RFC 9207 `iss` parameter to an authorization response URL."
  @spec put_response_issuer(String.t(), String.t()) :: String.t()
  def put_response_issuer(url, issuer) when is_binary(url) and is_binary(issuer) do
    uri = URI.parse(url)
    iss = URI.encode_query(%{"iss" => issuer})
    query = if uri.query in [nil, ""], do: iss, else: uri.query <> "&" <> iss
    URI.to_string(%{uri | query: query})
  end

  @doc """
  Registers a public PKCE client when every redirect URI is allowlisted.
  """
  @spec register_dynamic_client(map(), keyword()) ::
          {:ok, Client.t()} | {:error, atom(), String.t()}
  def register_dynamic_client(params, opts \\ []) when is_map(params) do
    Registration.register(params, opts)
  end

  @doc "RFC 7591 registration response for a public client."
  @spec client_registration_response(Client.t()) :: map()
  def client_registration_response(%Client{} = client) do
    %{
      "client_id" => client.id,
      "client_name" => client.name,
      "redirect_uris" => client.redirect_uris,
      "token_endpoint_auth_method" => "none",
      "grant_types" => ["authorization_code", "refresh_token"],
      "response_types" => ["code"],
      "client_id_issued_at" => DateTime.to_unix(client.inserted_at)
    }
  end

  @doc """
  True when dynamic registration accepts `uri`: loopback HTTP, an exact
  entry of `GoodBase.Oauth.Registration.redirect_allowlist/0`, or, when
  `GoodBase.Oauth.Registration.allow_any_https?/0`, any `https` URI with a
  host.
  """
  @spec allowed_redirect_uri?(String.t()) :: boolean()
  def allowed_redirect_uri?(uri) when is_binary(uri) do
    not String.contains?(uri, "*") and
      (loopback_http?(uri) or vendor_exact?(uri) or
         (https_redirect_uri?(uri) and Registration.allow_any_https?()))
  end

  def allowed_redirect_uri?(_), do: false

  @doc "True when `uri` is `https` with a host and no fragment, userinfo, whitespace or control characters."
  @spec https_redirect_uri?(term()) :: boolean()
  def https_redirect_uri?(uri) when is_binary(uri) do
    not unsafe_characters?(uri) and match?({:ok, %URI{scheme: "https"}}, parse_http_uri(uri))
  end

  def https_redirect_uri?(_), do: false

  @doc """
  True when `uri` may be a redirect URI of a client ID metadata document
  (CIMD) client: `https` with a host, `http` to a loopback host, or a
  native-app URI whose scheme is the scheme of a URI in
  `GoodBase.Oauth.Registration.redirect_allowlist/0` (for example `cursor://`).

  Every other scheme (`javascript`, `data`, `file`, unknown ones) is refused,
  as is a URI with a fragment, userinfo, whitespace or control characters.
  """
  @spec cimd_redirect_uri?(term()) :: boolean()
  def cimd_redirect_uri?(uri) when is_binary(uri) do
    with false <- unsafe_characters?(uri),
         %URI{scheme: scheme, host: host, fragment: nil, userinfo: nil}
         when is_binary(scheme) and is_binary(host) and host != "" <- URI.parse(uri) do
      case scheme do
        "https" -> true
        "http" -> loopback_host?(host)
        other -> other in native_redirect_schemes()
      end
    else
      _ -> false
    end
  end

  def cimd_redirect_uri?(_), do: false

  @doc "A reverse-domain private scheme and a single-slash callback path (RFC 8252 §7.1)."
  @spec native_redirect_uri?(term()) :: boolean()
  def native_redirect_uri?(uri) when is_binary(uri) do
    Regex.match?(~r{\A[a-z][a-z0-9-]*(?:\.[a-z0-9][a-z0-9-]*)+:(?:/[a-zA-Z0-9_-]+)+\z}, uri)
  end

  def native_redirect_uri?(_), do: false

  @doc "Checks a native callback against its own registration, not the shared DCR allowlist."
  @spec client_redirect_url?(term(), Client.t() | nil) :: boolean()
  def client_redirect_url?(url, %Client{metadata: %{"role" => "native"}} = client)
      when is_binary(url) do
    [callback | _] = String.split(url, "?", parts: 2)

    not unsafe_characters?(url) and not String.contains?(url, "#") and
      redirect_matches_client?(client, callback)
  end

  def client_redirect_url?(url, _client), do: client_redirect_url?(url)

  @doc """
  True when `url` may be sent to a browser as the way back to a client: its
  scheme is `http`, `https` or the scheme of a URI in
  `GoodBase.Oauth.Registration.redirect_allowlist/0`, and it holds no
  whitespace or control characters. The last check before a redirect page or
  an external redirect emits a client URL.
  """
  @spec client_redirect_url?(term()) :: boolean()
  def client_redirect_url?(url) when is_binary(url) do
    not unsafe_characters?(url) and
      case URI.parse(url) do
        %URI{scheme: scheme} when scheme in ["http", "https"] -> true
        %URI{scheme: scheme} when is_binary(scheme) -> scheme in native_redirect_schemes()
        _ -> false
      end
  end

  def client_redirect_url?(_), do: false

  # Non-http(s) schemes of the redirect allowlist: native-app callbacks.
  defp native_redirect_schemes do
    Registration.redirect_allowlist()
    |> Enum.map(&URI.parse(&1).scheme)
    |> Enum.reject(&(is_nil(&1) or &1 in ["http", "https"]))
  end

  defp unsafe_characters?(uri), do: String.match?(uri, ~r/[\x00-\x20\x7f]/)

  @doc "True when `requested` matches a registered redirect on `client`."
  @spec redirect_matches_client?(Client.t(), String.t() | nil) :: boolean()
  def redirect_matches_client?(%Client{metadata: %{"role" => "native"}} = client, requested) do
    id = client.id

    identity_basis(client) == :preregistered and client.redirect_uris == [requested] and
      native_redirect_uri?(requested) and
      Enum.any?(native_clients(), &match?(%{id: ^id, redirect_uris: [^requested]}, &1))
  end

  def redirect_matches_client?(%Client{redirect_uris: uris}, requested)
      when is_binary(requested) do
    Enum.any?(uris, &redirect_uri_match?(&1, requested))
  end

  def redirect_matches_client?(_, _), do: false

  @doc "True when `uri` is loopback HTTP with no fragment or userinfo."
  @spec loopback_http?(String.t()) :: boolean()
  def loopback_http?(uri) when is_binary(uri) do
    case parse_http_uri(uri) do
      {:ok, %URI{scheme: "http", host: host}} -> loopback_host?(host)
      _ -> false
    end
  end

  def loopback_http?(_), do: false

  @doc "Rewrites `scope` to the resource's configured allowlist, or assigns `:oauth_invalid_scope`."
  @spec canonicalize_scope(Plug.Conn.t()) :: Plug.Conn.t()
  def canonicalize_scope(%Plug.Conn{} = conn) do
    raw_scope = request_param(conn, "scope")
    target = fetch_resource(request_param(conn, "resource"))

    parsed =
      case {conn.assigns[:oauth_client], target} do
        {%Client{metadata: %{"role" => "native"}}, {:ok, :api}} ->
          parse_scope_with_allowed(raw_scope, ["api:read", "api:write"])

        {%Client{metadata: %{"role" => "native"}}, _} ->
          {:error, :invalid_scope}

        {_, {:ok, resource}} ->
          parse_scope(raw_scope, resource)

        {_, :error} ->
          parse_scope(raw_scope)
      end

    case parsed do
      {:ok, names} -> replace_param(conn, "scope", Enum.join(names, " "))
      {:error, :invalid_scope} -> Plug.Conn.assign(conn, :oauth_invalid_scope, true)
    end
  end

  @doc """
  Rewrites loopback `redirect_uri` on authorize/token requests to the
  registered URI so RFC 8252 §7.3 port-agnostic matching works with Boruta.
  """
  @spec canonicalize_redirect_uri(Plug.Conn.t()) :: Plug.Conn.t()
  def canonicalize_redirect_uri(%Plug.Conn{} = conn) do
    redirect_uri = request_param(conn, "redirect_uri")
    client_id = request_param(conn, "client_id")

    case canonical_loopback_redirect(client_id, redirect_uri) do
      {:ok, canonical} when canonical != redirect_uri ->
        conn
        |> replace_param("redirect_uri", canonical)
        |> Plug.Conn.assign(:oauth_original_redirect_uri, redirect_uri)

      _ ->
        conn
    end
  end

  @doc """
  Restores the original (possibly ephemeral-port) redirect URI after authorize.
  """
  @spec restore_redirect_url(String.t(), String.t() | nil) :: String.t()
  def restore_redirect_url(url, nil), do: url

  def restore_redirect_url(url, original) when is_binary(original) do
    uri = URI.parse(url)
    orig = URI.parse(original)

    orig
    |> Map.put(:query, uri.query)
    |> URI.to_string()
  end

  @doc """
  Inserts the development loopback client and MCP scopes when they are missing.

  Existing operator-managed records are left unchanged.
  """
  @spec ensure_local_client!() :: Client.t()
  def ensure_local_client! do
    {:ok, client} = Provisioning.ensure_local_client()
    client
  end

  @doc "Public grant types allowed for MCP clients."
  @spec public_grant_types() :: [String.t()]
  def public_grant_types, do: @public_grant_types

  @doc "True when development local-client provisioning is enabled."
  @spec provision_local_client?() :: boolean()
  def provision_local_client? do
    Keyword.get(oauth_env(), :provision_local_client, false) == true
  end

  defp oauth_env do
    Application.fetch_env!(:goodbase, GoodBase.Oauth)
  end

  defp vendor_exact?(uri) do
    uri in Registration.redirect_allowlist()
  end

  defp parse_http_uri(uri) do
    case URI.parse(uri) do
      %URI{scheme: scheme, host: host, fragment: nil, userinfo: nil} = parsed
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, parsed}

      _ ->
        :error
    end
  end

  defp loopback_host?(host) when is_binary(host) do
    MapSet.member?(@loopback_hosts, String.downcase(host))
  end

  defp canonical_loopback_redirect(client_id, redirect_uri)
       when is_binary(client_id) and is_binary(redirect_uri) do
    match_registered_loopback(get_client(client_id), redirect_uri)
  end

  defp canonical_loopback_redirect(_, _), do: :error

  defp match_registered_loopback(%Client{redirect_uris: uris}, redirect_uri) do
    Enum.find_value(uris, :error, &matching_loopback(&1, redirect_uri))
  end

  defp match_registered_loopback(_, _), do: :error

  defp matching_loopback(registered, redirect_uri) do
    if loopback_redirect_match?(registered, redirect_uri), do: {:ok, registered}
  end

  defp redirect_uri_match?(registered, requested) do
    loopback_redirect_match?(registered, requested) or registered == requested
  end

  defp loopback_redirect_match?(registered, requested) do
    with {:ok, a} <- parse_loopback(registered),
         {:ok, b} <- parse_loopback(requested) do
      a.scheme == b.scheme and a.host == b.host and a.path == b.path and a.query == b.query and
        a.fragment == b.fragment
    else
      _ -> false
    end
  end

  defp parse_loopback(uri) do
    case parse_http_uri(uri) do
      {:ok, %URI{scheme: "http", host: host, fragment: fragment} = parsed} ->
        if loopback_host?(host) do
          {:ok,
           %{
             scheme: "http",
             host: String.downcase(host),
             path: parsed.path || "/",
             query: parsed.query,
             fragment: fragment
           }}
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp account_slug_from_resource(resource) do
    prefix = issuer() <> "/accounts/"
    suffix = "/mcp"

    slug =
      resource
      |> String.replace_prefix(prefix, "")
      |> String.replace_suffix(suffix, "")

    if slug != resource and slug != "" and account_mcp_url(slug) == resource and
         Account.valid_slug?(slug) do
      {:ok, slug}
    else
      :error
    end
  end

  defp ok_active_account({:ok, account}), do: {:ok, account}
  defp ok_active_account(_), do: :error

  defp bind_client(conn, mode) do
    case request_param(conn, "client_id") do
      id when is_binary(id) and id != "" -> put_bound_client(conn, lookup_client(id, mode))
      _ -> conn
    end
  end

  defp lookup_client(id, :stored) do
    case get_client(id) do
      %Client{} = client -> {:ok, client, identity_basis(client)}
      nil -> {:error, :invalid_client}
    end
  end

  defp lookup_client(id, :resolved), do: resolve_client(id)

  defp put_bound_client(conn, {:ok, client, basis}) do
    conn
    |> Plug.Conn.assign(:oauth_client, client)
    |> Plug.Conn.assign(:oauth_identity_basis, basis)
    |> maybe_rewrite_client_id(client)
  end

  defp put_bound_client(conn, {:error, _}) do
    Plug.Conn.assign(conn, :oauth_invalid_client, true)
  end

  defp maybe_rewrite_client_id(conn, %Client{id: id}) do
    if request_param(conn, "client_id") == id,
      do: conn,
      else: replace_param(conn, "client_id", id)
  end

  defp fetched_param(%{__struct__: _}, _key), do: nil
  defp fetched_param(map, key) when is_map(map), do: Map.get(map, key)
  defp fetched_param(_, _), do: nil

  defp replace_param(conn, key, value) do
    %{
      conn
      | params: put_plain_map(conn.params, key, value),
        query_params: put_plain_map(conn.query_params, key, value),
        body_params: put_plain_map(conn.body_params, key, value)
    }
  end

  defp put_plain_map(%{__struct__: _} = map, _key, _value), do: map
  defp put_plain_map(map, key, value) when is_map(map), do: Map.put(map, key, value)
end
