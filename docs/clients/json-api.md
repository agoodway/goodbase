# JSON API

The JSON API lives under `/api/v1` and authenticates requests with a bearer token in `Authorization: Bearer <token>`. Goodbase serves the OpenAPI document at `/api/v1/openapi` and Swagger UI at `/api/v1/docs`.

| Caller | Token | Account selection |
| --- | --- | --- |
| A person | OAuth access token from the web app, `goodbase login`, or your own client | Send `X-Goodbase-Account: <slug>` on account-scoped routes. Omit it on user-scoped routes. |
| Software | Service account API key starting with `sk_sa_`, created at `/dashboard/accounts/<slug>/service-accounts` | Bound to its own account. Sending `X-Goodbase-Account` returns 400. |
| Software with short-lived tokens | OAuth access token from a service account's OAuth client via `POST /oauth/token` with `grant_type=client_credentials` | Bound to its own account. Sending `X-Goodbase-Account` returns 400. |
| Installation admin | Admin API key starting with `sk_adm_`, created at `/admin/api-keys` | Omit `X-Goodbase-Account` on installation-wide superadmin routes. Send `X-Goodbase-Account: <slug>` on cross-account routes with a cross-account admin key. |

Goodbase does not issue API keys to people, so human callers rely on `GoodBase.Oauth`, which is enabled by default. When you set `config :goodbase, GoodBase.Oauth, enabled: false`, human tokens return 401 on the JSON API, MCP endpoints, and PgRest if installed. People also cannot use `goodbase login`, the web, desktop, or iOS clients, the API socket, Realtime, or Runtime production reads. Service accounts cannot use OAuth clients while OAuth is off, though service account API keys and admin API keys keep working. See [Service accounts](../auth/service-accounts.md) for creating a service account, issuing credentials, assigning permissions, and suspending access.

Access control follows the same model as MCP tools. Every authenticated request passes two checks:

* **The token's scopes.** A token holds `api:read`, `api:write`, or both. Write scope does not imply read scope. A service account key can also hold `mcp:read` and `mcp:write` for the account's MCP endpoint, as described in [OAuth and MCP](../mcp/overview.md), and those scopes grant no JSON API access.
* **The caller's permissions.** Goodbase resolves a person's roles on every request. A service account holds its assigned permissions that also appear in `external_permissions`. Removing a permission takes effect on the next API request, and adding a permission to a service account works right away with its existing keys and tokens.

An unknown, expired, or revoked token returns 401. A credential for a suspended service account or suspended account also returns 401. When PostgreSQL is unreachable, the API returns 503 so clients can retry without discarding their token.

Each controller action declares its required scope and permission with `access`, and the OpenAPI document exposes both under `x-access`.

A fresh clone answers `GET /api/v1/me` with the caller's identity, along with the upstream routes listed in `/api/v1/openapi`. Your product app adds routes without editing `apps/goodbase` or `apps/goodbase_web`.

## Adding routes in your app

For a new account-scoped record type, `mix goodbase.gen.resource Widget name:string --app my_app --api` generates the controller, OpenAPI schemas, tests and, if your app has none, the router below. See [Getting started](../getting-started.md#4-write-the-app).

Define your product API routes in your own router and point `:api_router` at it in `config/user_app.exs`. `GoodBaseWeb.Router` forwards every `/api/v1` request that no upstream route matches to your router after running its `:api` pipeline for JSON parsing, CORS, and OpenAPI spec attachment. `use GoodBaseWeb.ApiRouter` defines the same `:api_authenticated` pipeline that upstream routes use. That pipeline authenticates the bearer token, and your controller decides who can call each action.

```elixir
defmodule MyAppWeb.ApiRouter do
  use GoodBaseWeb.ApiRouter

  scope "/api/v1", MyAppWeb.Api do
    pipe_through :api_authenticated

    get "/invoices", InvoiceController, :index
    post "/invoices", InvoiceController, :create
  end
end
```

```elixir
# config/user_app.exs
config :goodbase_web, :api_router, MyAppWeb.ApiRouter
```

Declare authorization rules with `access`, declare OpenAPI operations with `operation`, and delegate errors to `GoodBaseWeb.FallbackController`. See `GoodBaseWeb.Api.V1.MeController` for the reference implementation.

```elixir
defmodule MyAppWeb.Api.InvoiceController do
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBaseWeb.Schemas.ErrorResponse
  alias MyAppWeb.Schemas.{InvoiceParams, InvoiceResponse, InvoiceListResponse}

  action_fallback GoodBaseWeb.FallbackController

  tags(["Invoices"])

  access :index, scope: :read, permission: "invoices:view"
  access :create, scope: :write, permission: "invoices:create"

  operation(:index,
    summary: "List invoices",
    responses: [
      ok: {"The account's invoices", "application/json", InvoiceListResponse},
      unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse}
    ]
  )

  def index(conn, _params) do
    invoices = MyApp.Invoices.list_invoices(conn.assigns.current_scope)
    json(conn, %{data: Enum.map(invoices, &%{id: &1.id, amount: &1.amount})})
  end

  operation(:create,
    summary: "Create an invoice",
    request_body: {"The invoice", "application/json", InvoiceParams},
    responses: [
      created: {"The invoice", "application/json", InvoiceResponse},
      forbidden:
        {"A token without api:write, or a missing permission", "application/json", ErrorResponse}
    ]
  )

  def create(conn, params) do
    with {:ok, invoice} <- MyApp.Invoices.create_invoice(conn.assigns.current_scope, params) do
      conn
      |> put_status(:created)
      |> json(%{data: %{id: invoice.id, amount: invoice.amount}})
    end
  end
end
```

Define `InvoiceParams`, `InvoiceResponse`, and `InvoiceListResponse` as `OpenApiSpex.schema/1` modules in your app, following the modules in `GoodBaseWeb.Schemas`. When an action returns `{:error, :not_found}`, `{:error, :forbidden}`, `{:error, :unauthorized}`, `{:error, :conflict}`, `{:error, :payment_required}`, `{:error, :too_many_requests}`, or `{:error, changeset}`, `GoodBaseWeb.FallbackController` renders the matching JSON error response.

Follow these rules when adding routes:

* Write full paths including `/api/v1`. Upstream forwarding reaches only routes under `/api/v1`.
* Pipe routes through `:api_authenticated`. Do not pipe through `:api` because `GoodBaseWeb.Router` has already run it.
* Declare an `access` rule on every action. Pass `scope: :read` or `scope: :write` and `permission:` set to a catalog permission name or `nil` for any account member, or pass `public: true` for explicitly anonymous actions. `:goodbase_web` refuses to start if any reachable route lacks a rule or names a permission outside the catalog. A missing scope returns 403 with `WWW-Authenticate: Bearer error="insufficient_scope", scope="<scope>"`. A missing permission returns 403.
* Actions with a named permission accept service accounts by default. Add `service_account: false` to block service accounts. Actions with `permission: nil` reject service accounts unless you add `service_account: true`.

```elixir
access :index, scope: :read, permission: "invoices:view"
access :mine, scope: :read, permission: "invoices:view", service_account: false
access :rates, scope: :read, permission: nil, service_account: true
```

  Add any permission you want service accounts to hold to `config :goodbase, GoodBase.ServiceAccounts, external_permissions: [...]`, or no service account can receive it.
* Expect `conn.assigns.current_user` and `current_scope.user` to be `nil` for service accounts. Scope queries by `current_account`, and read the actor from `GoodBase.Accounts.Scope.principal/1`.
* Avoid colliding with upstream verbs and paths. `GoodBaseWeb.Router` matches first, so a duplicate product route never runs and `GoodBaseWeb.ApiSpec` omits it. Do not add `OPTIONS` routes because upstream preflight handles every API path.
* Treat `access` as the first gate. Guard writes inside your context functions with `GoodBase.Authorization.permission_transaction/3`, and scope every query to `current_account`.
* Restart the dev server to inspect new routes at `/api/v1/openapi`. `GoodBaseWeb.ApiSpec` merges your routes alongside upstream routes, and `OpenApiSpex` caches the document on the first request.
* Run `just export-client-contract <dir>` from the repository root, then run `just spec-app <dir>` in your standalone web or iOS checkout using the same absolute directory.
* Run `just cli spec-app` to snapshot product operations into `clients/cli/src/commands/app_openapi.json`. The admin CLI test suite fails until you add a command for each new `superadmin: true` operation, as described in the [CLI README](../../clients/cli/README.md). Put commands for customers in your copy of the [customer CLI template](https://github.com/agoodway/goodbase-cli).

## Testing your routes

Configuring `:api_router` in `config/user_app.exs` exposes your routes in every environment, including test. Test each route the way a real client calls it. For a service account, mint a key with `GoodBase.AccountsFixtures.service_account_api_key_fixture(account, permissions: ["invoices:view"])`. For a person, mint a token with `GoodBase.AccountsFixtures.oauth_access_token_fixture(user)` and send `X-Goodbase-Account`. Pass either token in `Authorization: Bearer <token>`, and validate the response body against its schema with `OpenApiSpex.TestAssertions.assert_schema(body, "InvoiceResponse", GoodBaseWeb.ApiSpec.spec())`. Upstream tests install their own fixture router only for the duration of their test runs.
