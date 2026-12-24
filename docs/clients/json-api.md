# JSON API

The API lives under `/api/v1` and takes a bearer token:
`Authorization: Bearer <token>`. The OpenAPI document is served at
`/api/v1/openapi`, and Swagger UI at `/api/v1/docs`.

| Caller | Token | Account |
| --- | --- | --- |
| A person | OAuth access token, from the web app, `goodbase login` or your own client | `X-Goodbase-Account: <slug>` on every account route |
| Software | Service account API key (`sk_sa_...`), made at `/dashboard/accounts/<slug>/service-accounts` | Its own. Sending `X-Goodbase-Account` answers 400 |
| Software, with short-lived tokens | OAuth access token from a service account's OAuth client, through `POST /oauth/token` with `grant_type=client_credentials` | Its own, as with a key |
| Installation admin | Admin API key (`sk_adm_...`), made at `/admin/api-keys` | `X-Goodbase-Account: <slug>`, on routes that allow it |

There are no API keys for people, so people need `GoodBase.Oauth`, which is on
by default. With `config :goodbase, GoodBase.Oauth, enabled: false`, a person's
token answers 401 on the JSON API, the MCP endpoints and PgRest, and people
cannot use the CLI's sign-in, the web, desktop and iOS clients, the API socket,
Realtime or Runtime production reads. Service accounts cannot use OAuth clients
then. Service account and admin keys keep working. See
[Service accounts](../auth/service-accounts.md) for creating one, its keys and
OAuth clients, its permissions, and what suspending it does.

Access works as it does for MCP tools. A request passes two checks:

* **The token's scopes.** A token holds `api:read`, `api:write` or both. Write
  does not imply read. A service account key may also hold `mcp:read` and
  `mcp:write`, for the account's MCP endpoint (see "OAuth and MCP"); those grant
  nothing here.
* **The caller's permissions.** A person's roles are resolved on every request.
  A service account has the permissions assigned to it that are also in
  `external_permissions`. Someone who loses a permission loses it in the API at
  once, and a permission added to a service account works at once with its
  existing keys and tokens.

An unknown, expired or revoked token answers 401, and so does a key whose service
account or account is suspended. When the database cannot be reached the API
answers 503, so a client should retry and keep its token.

Each action declares which scope and which permission it needs with `access`,
and the spec lists both under `x-access`.

A fresh clone answers `GET /api/v1/me`, which tells the caller who they are, and
the upstream routes listed in the spec. Your app adds routes without editing
`apps/goodbase` or `apps/goodbase_web`.

### Adding routes in your app

Your API routes live in your own router, and `config` names it. The upstream
router sends every `/api/v1` request that none of its own routes takes to
yours, after its `:api` pipeline has run (JSON only, CORS, the OpenAPI spec).
`use GoodBaseWeb.ApiRouter` gives your router the `:api_authenticated`
pipeline the upstream routes use. It checks the token; the controller decides
what the caller may do.

    defmodule MyAppWeb.ApiRouter do
      use GoodBaseWeb.ApiRouter

      scope "/api/v1", MyAppWeb.Api do
        pipe_through :api_authenticated

        get "/invoices", InvoiceController, :index
        post "/invoices", InvoiceController, :create
      end
    end

    # config/user_app.exs
    config :goodbase_web, :api_router, MyAppWeb.ApiRouter

A controller declares who may call each action with `access`, and each
action with `operation`, so it appears in the spec. It hands errors to the
upstream fallback controller. `GoodBaseWeb.Api.V1.MeController` is the
reference.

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
          forbidden: {"A token without api:write, or a missing permission", "application/json",
           ErrorResponse}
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

`InvoiceParams`, `InvoiceResponse` and `InvoiceListResponse` are
`OpenApiSpex.schema/1` modules in your app, like those in
`GoodBaseWeb.Schemas`. Return `{:error, :not_found | :forbidden |
:unauthorized | changeset}` and the fallback controller renders it.

Rules for routes:

* Write paths in full, `/api/v1` included. Only routes under `/api/v1` are
  reached.
* `pipe_through :api_authenticated`: your router has no other authentication.
  Do not pipe through `:api`; it has already run.
* Every action has an `access` rule, like an MCP tool. `scope:` is `:read`
  or `:write`; `permission:` is a catalog name, or `nil` for any member of the
  account. `:goodbase_web` refuses to start when a route reaches an
  action without one, or a rule names a permission outside the catalog. A
  missing scope answers 403 with `WWW-Authenticate: Bearer
  error="insufficient_scope"`; a missing permission answers 403.
* An action with a permission accepts service accounts. Add
  `service_account: false` to refuse them. With `permission: nil` they are refused
  unless the rule says `service_account: true`:

      access :index, scope: :read, permission: "invoices:view"
      access :mine, scope: :read, permission: "invoices:view", service_account: false
      access :rates, scope: :read, permission: nil, service_account: true

  List the permission in `config :goodbase, GoodBase.ServiceAccounts,
  external_permissions: [...]` too, or no service account can have it.
* `conn.assigns.current_user` and `current_scope.user` are `nil` for a service
  account. Scope queries by `current_account`, and take the actor from
  `GoodBase.Accounts.Scope.principal/1`.
* The upstream router matches first. A route with the same verb and path as an
  upstream one never runs, and is left out of the spec. The upstream preflight
  route answers `OPTIONS` for every API path, so do not add your own.
* `access` is the first gate. Guard writes in the context function too, as a
  page would (`GoodBase.Authorization.permission_transaction/3`), and scope
  every query to `current_account`.
* Your routes appear in the one spec, `GoodBaseWeb.ApiSpec`, beside upstream's.
  The served spec is cached on its first request, so restart the server to see
  a new route at `/api/v1/openapi` in dev.
* Run `just export-client-contract <dir>` from the repository root and `just spec-app <dir>` in the standalone web checkout.
* `just cli spec-app` snapshots product operations in `clients/cli/src/commands/app_openapi.json`. A
  CLI test then fails until each new operation has a command; its README says
  how to add one.

### Testing your routes

Naming your router in `config/user_app.exs` means every environment, test
included, serves it. Test a route as a client calls it. For a service account,
create a key with `GoodBase.AccountsFixtures.service_account_api_key_fixture(account,
permissions: ["invoices:view"])`. For a person, get a token with
`GoodBase.AccountsFixtures.oauth_access_token_fixture(user)` and send
`X-Goodbase-Account` as well. Send either as `Authorization: Bearer <token>`, and
check the body against its schema with
`OpenApiSpex.TestAssertions.assert_schema(body, "InvoiceResponse",
GoodBaseWeb.ApiSpec.spec())`. Upstream tests install their own fixture router
only while they run.

