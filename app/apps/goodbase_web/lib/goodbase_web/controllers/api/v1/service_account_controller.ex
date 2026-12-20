defmodule GoodBaseWeb.Api.V1.ServiceAccountController do
  @moduledoc """
  The account's service accounts and their credentials.

  For people only, signed in with OAuth: a service account cannot manage
  service accounts, and neither can an admin key.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.{Oauth, ServiceAccounts}
  alias GoodBase.ServiceAccounts.{Credential, Credentials}

  alias GoodBaseWeb.Schemas.{
    ErrorResponse,
    ServiceAccountCreateRequest,
    ServiceAccountCredentialCreatedResponse,
    ServiceAccountCredentialCreateRequest,
    ServiceAccountCredentialListResponse,
    ServiceAccountCredentialResponse,
    ServiceAccountListResponse,
    ServiceAccountPermissionsRequest,
    ServiceAccountResponse,
    ServiceAccountStatusRequest,
    ServiceAccountUpdateRequest,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController
  plug :private_response

  tags(["Service accounts"])

  access(:index, scope: :read, permission: "service_accounts:view", service_account: false)
  access(:show, scope: :read, permission: "service_accounts:view", service_account: false)
  access(:credentials, scope: :read, permission: "service_accounts:view", service_account: false)
  access(:create, scope: :write, permission: "service_accounts:manage", service_account: false)
  access(:update, scope: :write, permission: "service_accounts:manage", service_account: false)

  access(:update_permissions,
    scope: :write,
    permission: "service_accounts:delegate",
    service_account: false
  )

  access(:suspend, scope: :write, permission: "service_accounts:manage", service_account: false)
  access(:resume, scope: :write, permission: "service_accounts:manage", service_account: false)
  access(:revoke, scope: :write, permission: "service_accounts:manage", service_account: false)

  access(:create_credential,
    scope: :write,
    permission: "service_accounts:manage",
    service_account: false
  )

  access(:revoke_credential,
    scope: :write,
    permission: "service_accounts:manage",
    service_account: false
  )

  @default_limit 25
  @max_limit 100

  @id [id: [in: :path, type: :string, required: true, description: "Service account UUID"]]
  @credential_id [
    credential_id: [in: :path, type: :string, required: true, description: "Credential UUID"]
  ]

  @mutation %{kind: "mutation", invalidates: ["service_accounts"]}
  # Retiring a service account also revokes its credentials.
  @retirement %{
    kind: "mutation",
    invalidates: ["service_accounts", "service_account_credentials"]
  }

  @denied [
    bad_request: {"Missing or invalid account header", "application/json", ErrorResponse},
    unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
    forbidden:
      {"Missing scope or permission, or not a person signed in with OAuth", "application/json",
       ErrorResponse}
  ]
  @missing [not_found: {"No such target in this account", "application/json", ErrorResponse}]
  @invalid [
    unprocessable_entity: {"An invalid field", "application/json", ValidationErrorResponse}
  ]
  @conflict [
    conflict:
      {"A stale `lock_version`, or a status that does not allow the change", "application/json",
       ErrorResponse}
  ]

  operation(:index,
    summary: "List service accounts",
    description: "The account's service accounts in id order, including revoked ones.",
    "x-goodbase": %{
      kind: "query",
      resource: "service_accounts",
      cache: %{persist: false},
      pagination: %{type: "cursor", parameter: "after", next: "next_after"}
    },
    parameters: [
      limit: [in: :query, type: :integer, description: "1 to 100, default 25"],
      after: [in: :query, type: :string, description: "The `next_after` of the previous page"]
    ],
    responses:
      [ok: {"Service accounts", "application/json", ServiceAccountListResponse}] ++
        @denied ++ @missing ++ @invalid
  )

  operation(:show,
    summary: "Get a service account",
    "x-goodbase": %{kind: "query", resource: "service_accounts", cache: %{persist: false}},
    parameters: @id,
    responses:
      [ok: {"Service account", "application/json", ServiceAccountResponse}] ++
        @denied ++ @missing
  )

  operation(:create,
    summary: "Create a service account",
    description: "Creates an active service account without permissions or credentials.",
    "x-goodbase": @mutation,
    request_body:
      {"Name and purpose", "application/json", ServiceAccountCreateRequest, required: true},
    responses:
      [created: {"New service account", "application/json", ServiceAccountResponse}] ++
        @denied ++ @missing ++ @invalid
  )

  operation(:update,
    summary: "Change a service account",
    description:
      "Changes the fields you send. Changing the daily cap also needs `spending:manage`.",
    "x-goodbase": @mutation,
    parameters: @id,
    request_body: {"Changes", "application/json", ServiceAccountUpdateRequest, required: true},
    responses:
      [ok: {"Updated service account", "application/json", ServiceAccountResponse}] ++
        @denied ++ @missing ++ @conflict ++ @invalid
  )

  operation(:update_permissions,
    summary: "Replace a service account's permissions",
    description:
      "Live credentials use the new permissions at once. Also needs `service_accounts:manage`, " <>
        "and you must hold every permission in the list yourself.",
    "x-goodbase": @mutation,
    parameters: @id,
    request_body:
      {"The complete new list", "application/json", ServiceAccountPermissionsRequest,
       required: true},
    responses:
      [ok: {"Updated service account", "application/json", ServiceAccountResponse}] ++
        @denied ++ @missing ++ @conflict ++ @invalid
  )

  operation(:suspend,
    summary: "Suspend a service account",
    description:
      "Pauses its credentials, ends the access tokens of its OAuth clients and stops its " <>
        "background work. Permissions and credentials are kept.",
    "x-goodbase": @mutation,
    parameters: @id,
    request_body: {"Reason", "application/json", ServiceAccountStatusRequest, required: true},
    responses:
      [ok: {"Suspended service account", "application/json", ServiceAccountResponse}] ++
        @denied ++ @missing ++ @conflict ++ @invalid
  )

  operation(:resume,
    summary: "Resume a suspended service account",
    description:
      "Its credentials work again. Also needs `service_accounts:delegate`, and you must hold " <>
        "every permission of the service account yourself. Answers 409 when it has a " <>
        "permission that service accounts may no longer hold: replace its permissions first.",
    "x-goodbase": @mutation,
    parameters: @id,
    request_body: {"Reason", "application/json", ServiceAccountStatusRequest, required: true},
    responses:
      [ok: {"Active service account", "application/json", ServiceAccountResponse}] ++
        @denied ++ @missing ++ @conflict ++ @invalid
  )

  operation(:revoke,
    summary: "Revoke a service account",
    description:
      "Retires the service account for good, with all its credentials. This cannot be undone.",
    "x-goodbase": @retirement,
    parameters: @id,
    request_body: {"Reason", "application/json", ServiceAccountStatusRequest, required: true},
    responses:
      [ok: {"Revoked service account", "application/json", ServiceAccountResponse}] ++
        @denied ++ @missing ++ @conflict ++ @invalid
  )

  operation(:credentials,
    summary: "List a service account's credentials",
    description: "Newest first, including revoked ones. Secrets are never returned.",
    "x-goodbase": %{
      kind: "query",
      resource: "service_account_credentials",
      cache: %{persist: false}
    },
    parameters: @id,
    responses:
      [ok: {"Credentials", "application/json", ServiceAccountCredentialListResponse}] ++
        @denied ++ @missing
  )

  operation(:create_credential,
    summary: "Create an API key or OAuth client for a service account",
    description:
      "`kind` is `api_key`, the default, or `oauth_client`. An API key is sent with every " <>
        "request. An OAuth client exchanges its `client_id` and `client_secret` at " <>
        "`/oauth/token` for short-lived access tokens, with the `client_credentials` grant. " <>
        "The response holds the key's token or the client's secret, which cannot be read " <>
        "again. Unless you own the account, you must hold every permission of the service " <>
        "account yourself. The credential cannot reach further than your own token: " <>
        "`api:read` and `mcp:read` need a token with `api:read`, `api:write` and `mcp:write` " <>
        "one with `api:write`, and any other scope must be on the token itself.",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    parameters: @id,
    request_body:
      {"New API key or OAuth client", "application/json", ServiceAccountCredentialCreateRequest,
       required: true},
    responses:
      [
        created:
          {"New credential and its secret", "application/json",
           ServiceAccountCredentialCreatedResponse},
        conflict:
          {"The service account is not active or has the most active credentials allowed, or " <>
             "an OAuth client was asked for while OAuth is turned off", "application/json",
           ErrorResponse}
      ] ++ @denied ++ @missing ++ @invalid
  )

  operation(:revoke_credential,
    summary: "Revoke a credential",
    description:
      "The credential stops working at once and for good, with every access token of an " <>
        "OAuth client. Revoking it again changes nothing.",
    "x-goodbase": %{kind: "mutation", invalidates: ["service_account_credentials"]},
    parameters: @id ++ @credential_id,
    responses:
      [ok: {"Revoked credential", "application/json", ServiceAccountCredentialResponse}] ++
        @denied ++ @missing
  )

  defp private_response(conn, _), do: put_resp_header(conn, "cache-control", "private, no-store")

  @doc "Lists the account's service accounts."
  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def index(conn, params) do
    with {:ok, limit} <- limit(params["limit"]),
         {:ok, page} <- ServiceAccounts.list(scope(conn), limit: limit, after: params["after"]) do
      json(conn, %{data: Enum.map(page.entries, &service_json/1), next_after: page.next_cursor})
    else
      {:error, :invalid_options} -> {:error, {:invalid, :after}}
      error -> refuse(conn, error)
    end
  end

  @doc "Returns one service account."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def show(conn, %{"id" => id}),
    do: respond_service(conn, ServiceAccounts.fetch(scope(conn), id))

  @doc "Creates a service account without permissions or credentials."
  @spec create(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def create(conn, params) do
    result = ServiceAccounts.create(scope(conn), attrs(params, [:name, :purpose]))
    conn |> put_status(:created) |> respond_service(result)
  end

  @doc "Changes the name, the purpose or the daily cap."
  @spec update(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def update(conn, params) do
    attrs = attrs(params, [:name, :purpose, :daily_usd_cents])

    change(
      conn,
      params,
      &ServiceAccounts.update(&1, &2, attrs, &3),
      "Changing the daily cap needs the spending:manage permission."
    )
  end

  @doc "Replaces all the permissions of a service account."
  @spec update_permissions(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def update_permissions(conn, params) do
    with {:ok, names} <- names(params["permissions"]),
         [] <- Enum.uniq(names) -- MapSet.to_list(ServiceAccounts.delegable_permissions()) do
      change(
        conn,
        params,
        &ServiceAccounts.replace_permissions(&1, &2, names, &3),
        "You need the service_accounts:manage and service_accounts:delegate permissions, " <>
          "and must hold every permission you give."
      )
    else
      {:error, _} = error ->
        error

      refused ->
        message = "cannot be given to a service account: #{Enum.join(refused, ", ")}"
        conn |> put_status(422) |> json(%{errors: %{permissions: [message]}})
    end
  end

  @doc "Suspends a service account."
  @spec suspend(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def suspend(conn, params), do: change(conn, params, &ServiceAccounts.suspend/3)

  @doc "Resumes a suspended service account."
  @spec resume(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def resume(conn, params) do
    change(
      conn,
      params,
      &ServiceAccounts.resume/3,
      "You need the service_accounts:delegate permission, and must hold " <>
        "every permission of this service account, to resume it."
    )
  end

  @doc "Retires a service account and all its credentials for good."
  @spec revoke(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def revoke(conn, params), do: change(conn, params, &ServiceAccounts.revoke/3)

  @doc "Lists a service account's credentials, without their secrets."
  @spec credentials(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def credentials(conn, %{"id" => id}) do
    case Credentials.list_credentials(scope(conn), id) do
      {:ok, credentials} -> json(conn, %{data: Enum.map(credentials, &credential_json/1)})
      error -> refuse(conn, error)
    end
  end

  @doc "Creates an API key or an OAuth client and returns its secret, this once."
  @spec create_credential(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def create_credential(conn, %{"id" => id} = params) do
    with {:ok, kind} <- kind(conn, Map.get(params, "kind", "api_key")),
         :ok <- covered(conn, params["scopes"]) do
      create_kind(conn, kind, id, attrs(params, [:name, :scopes, :expires_at]))
    end
  end

  defp kind(_, "api_key"), do: {:ok, :api_key}

  defp kind(conn, "oauth_client") do
    if Oauth.enabled?(),
      do: {:ok, :oauth_client},
      else: detail(conn, 409, "OAuth is turned off, so an OAuth client could not be used.")
  end

  defp kind(conn, _) do
    conn |> put_status(422) |> json(%{errors: %{kind: ["must be api_key or oauth_client"]}})
  end

  defp covered(conn, requested) do
    case uncovered_scopes(requested, conn.assigns.current_oauth_token.scopes) do
      [] ->
        :ok

      scopes ->
        detail(
          conn,
          403,
          "Your token does not cover these scopes, so it cannot create a credential with " <>
            "them: " <> Enum.join(scopes, ", ")
        )
    end
  end

  defp create_kind(conn, :api_key, id, attrs) do
    result = Credentials.create_api_key(scope(conn), id, attrs)
    respond_created(conn, result, fn _, token -> %{token: token} end)
  end

  defp create_kind(conn, :oauth_client, id, attrs) do
    result = Credentials.create_oauth_client(scope(conn), id, attrs)

    respond_created(conn, result, fn credential, secret ->
      %{client_id: credential.oauth_client_id, client_secret: secret}
    end)
  end

  defp respond_created(conn, {:ok, credential, secret}, revealed) do
    data = Map.put(revealed.(credential, secret), :credential, credential_json(credential))
    conn |> put_status(:created) |> json(%{data: data})
  end

  defp respond_created(conn, error, _) do
    refuse(
      conn,
      error,
      "You must hold every permission of this service account to create a credential for it, " <>
        "because the credential can use them. Ask an owner of the account to create it."
    )
  end

  @covered_by %{"mcp:read" => "api:read", "mcp:write" => "api:write"}

  # The requested scopes that reach further than the caller's token. A person's
  # API token never holds MCP scopes, so its API scopes stand for them. Unknown
  # scopes are left to the changeset, which names the field.
  defp uncovered_scopes(requested, held) when is_list(requested) do
    for scope <- Credential.scopes(),
        scope in requested,
        Map.get(@covered_by, scope, scope) not in held,
        do: scope
  end

  defp uncovered_scopes(_, _), do: []

  @doc "Revokes one credential for good."
  @spec revoke_credential(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def revoke_credential(conn, %{"id" => id, "credential_id" => credential_id}) do
    case Credentials.revoke_credential(scope(conn), id, credential_id) do
      {:ok, credential} -> json(conn, %{data: credential_json(credential)})
      error -> refuse(conn, error)
    end
  end

  defp scope(conn), do: conn.assigns.current_scope

  defp attrs(params, keys) do
    for key <- keys, {:ok, value} <- [Map.fetch(params, to_string(key))], into: %{} do
      {key, value}
    end
  end

  defp names(names) when is_list(names) do
    if Enum.all?(names, &is_binary/1), do: {:ok, names}, else: {:error, {:invalid, :permissions}}
  end

  defp names(_), do: {:error, {:invalid, :permissions}}

  defp limit(nil), do: {:ok, @default_limit}

  defp limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {limit, ""} when limit in 1..@max_limit -> {:ok, limit}
      _ -> {:error, {:invalid, :limit}}
    end
  end

  defp limit(_), do: {:error, {:invalid, :limit}}

  defp change(conn, %{"id" => id} = params, fun, denied \\ nil) do
    version = params["lock_version"]

    if is_integer(version) and version > 0 do
      case fun.(scope(conn), id, lock_version: version, reason: params["reason"]) do
        {:error, :invalid_options} -> {:error, {:invalid, :reason}}
        result -> respond_service(conn, result, denied)
      end
    else
      {:error, {:invalid, :lock_version}}
    end
  end

  defp respond_service(conn, result, denied \\ nil)

  defp respond_service(conn, {:ok, service}, _),
    do: json(conn, %{data: service_json(service)})

  defp respond_service(conn, error, denied), do: refuse(conn, error, denied)

  defp refuse(conn, error, denied \\ nil)
  defp refuse(_, {:error, :unauthorized}, nil), do: {:error, :forbidden}
  defp refuse(conn, {:error, :unauthorized}, denied), do: detail(conn, 403, denied)

  defp refuse(conn, {:error, :stale}, _) do
    detail(
      conn,
      409,
      "The service account changed since you read it. Read it again and send its new lock_version."
    )
  end

  defp refuse(conn, {:error, :invalid_transition}, _),
    do: detail(conn, 409, "The service account's status does not allow this change.")

  defp refuse(conn, {:error, {:permissions_not_offered, names}}, _) do
    detail(
      conn,
      409,
      "Service accounts may no longer hold #{Enum.join(names, ", ")}. " <>
        "Replace its permissions without them first, then resume it."
    )
  end

  defp refuse(conn, {:error, :service_account_inactive}, _),
    do:
      detail(conn, 409, "The service account is not active, so it cannot have a new credential.")

  defp refuse(conn, {:error, :credential_limit}, _) do
    detail(
      conn,
      409,
      "The service account has the most active credentials allowed. Revoke one first."
    )
  end

  defp refuse(_, error, _), do: error

  defp detail(conn, status, detail),
    do: conn |> put_status(status) |> json(%{errors: %{detail: detail}})

  defp service_json(service) do
    Map.take(
      service,
      ~w(id name purpose status reason daily_usd_cents assigned_permissions
         effective_permissions external_effective_permissions lock_version creator_id
         inserted_at updated_at)a
    )
  end

  defp credential_json(credential) do
    Map.take(
      credential,
      ~w(id service_account_id kind name scopes secret_prefix oauth_client_id status expires_at
         last_used_at created_by_user_id revoked_by_user_id revoked_at inserted_at)a
    )
  end
end
