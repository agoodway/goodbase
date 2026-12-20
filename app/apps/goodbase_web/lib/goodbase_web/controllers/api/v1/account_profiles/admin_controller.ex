defmodule GoodBaseWeb.Api.V1.AccountProfiles.AdminController do
  @moduledoc "Installation-wide operator actions require an admin API key and fresh superadmin status."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess
  alias GoodBase.AccountProfiles
  alias GoodBase.AccountProfiles.Input
  alias GoodBaseWeb.AccountProfiles.ApiSchemas
  alias GoodBaseWeb.Api.V1.AccountProfiles.Response

  plug :admin_key
  tags(["Account profile administration"])
  access(:query, scope: :read, superadmin: true)
  access(:preview, scope: :write, superadmin: true)
  access(:apply, scope: :write, superadmin: true)

  operation(:query,
    operation_id: "queryAccountProfiles",
    summary: "Inspect profiles, assignments, exposure, history or usage",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    request_body:
      {"Paged operator query", "application/json", ApiSchemas.query(), required: true},
    responses: ApiSchemas.responses(:page)
  )

  operation(:preview,
    operation_id: "previewAccountProfileChange",
    summary: "Preview a change without committing",
    description:
      "Use assign or bulk_assign to preview reassignment. Omit retain_keys to preserve all exceptions.",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    request_body:
      {"Proposed change", "application/json", ApiSchemas.command(false), required: true},
    responses: ApiSchemas.responses(:preview)
  )

  operation(:apply,
    operation_id: "applyAccountProfileChange",
    summary: "Apply the same command with its preview token",
    "x-goodbase": %{kind: "action", cache: %{persist: false}},
    request_body:
      {"Confirmed change", "application/json", ApiSchemas.command(true), required: true},
    responses: ApiSchemas.responses(:object)
  )

  defp admin_key(%{assigns: %{current_admin_api_key: %{}}} = conn, _), do: conn

  defp admin_key(conn, _), do: conn |> Response.send_result({:error, :unauthorized}) |> halt()

  @doc "Run an authorized operator inspection."
  def query(conn, _) do
    result =
      with {:ok, q} <- Input.query(conn.body_params),
           do: AccountProfiles.query(conn.assigns.current_scope, q)

    Response.send_result(conn, result)
  end

  @doc "Return a preview without committing changes."
  def preview(conn, _) do
    result =
      with {:ok, c} <- Input.command(conn.body_params),
           do: AccountProfiles.preview(conn.assigns.current_scope, c)

    Response.send_result(conn, result)
  end

  @doc "Apply a command bound to a fresh preview token."
  def apply(conn, _) do
    {token, params} = Map.pop(conn.body_params, "token")

    result =
      with {:ok, c} <- Input.command(params),
           do: AccountProfiles.apply_change(conn.assigns.current_scope, c, token)

    Response.send_result(conn, result)
  end
end
