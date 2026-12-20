defmodule GoodBaseWeb.Api.V1.AccountProfiles.AccountController do
  @moduledoc "Private, read-only policy and usage views for the current account."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess
  alias GoodBase.AccountProfiles
  alias GoodBase.AccountProfiles.Input
  alias GoodBaseWeb.AccountProfiles.{AccountSpec, ApiSchemas}
  alias GoodBaseWeb.Api.V1.AccountProfiles.Response

  tags(["Account profile"])
  access(:profile, scope: :read, permission: nil, service_account: true)
  access(:usage, scope: :read, permission: nil, service_account: true)
  access(:openapi, scope: :read, permission: nil, service_account: true)
  @profile ~w(read_effective_profile list_visible_expirations)
  @usage ~w(read_usage read_usage_history)

  operation(:profile,
    operation_id: "getAccountProfile",
    summary: "Read effective values or visible expirations",
    "x-goodbase": %{
      kind: "query",
      resource: "account_profile",
      cache: %{persist: false, stale_seconds: 0}
    },
    parameters: ApiSchemas.parameters(@profile),
    responses: ApiSchemas.responses(:page)
  )

  operation(:usage,
    operation_id: "getAccountUsage",
    summary: "Read current usage or historical periods",
    "x-goodbase": %{
      kind: "query",
      resource: "account_usage",
      cache: %{persist: false, stale_seconds: 0}
    },
    parameters: ApiSchemas.parameters(@usage),
    responses: ApiSchemas.responses(:page)
  )

  operation(:openapi,
    operation_id: "getAccountOpenApi",
    summary: "OpenAPI operations available to this credential and account",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    responses: ApiSchemas.responses(:object)
  )

  @doc "Return effective values or visible expirations for the selected account."
  def profile(conn, params), do: read(conn, params, @profile)

  @doc "Return current limits and balances or usage history for the selected account."
  def usage(conn, params), do: read(conn, params, @usage)

  @doc "Serve the caller’s permitted operations with private caching directives."
  def openapi(conn, _), do: AccountSpec.render(conn)

  defp read(conn, params, actions) do
    action = Map.get(params, "action", hd(actions))

    result =
      with true <- action in actions,
           true <- Enum.all?(Map.keys(params), &(&1 in ~w(action page page_size key))),
           {:ok, q} <- Input.query(Map.put(params, "action", action)) do
        AccountProfiles.query(conn.assigns.current_scope, q)
      else
        _ -> {:error, :invalid_input}
      end

    Response.send_result(conn, result)
  end
end
