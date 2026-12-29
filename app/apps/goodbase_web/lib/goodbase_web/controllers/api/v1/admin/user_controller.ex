defmodule GoodBaseWeb.Api.V1.Admin.UserController do
  @moduledoc """
  The installation's users, read-only, for an admin API key.

  Superadmin rights, impersonation and passwords stay in the browser: see
  `GoodBase.Accounts.AdminAccess`.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.{Accounts, AdminJSON}
  alias GoodBase.Accounts.User

  alias GoodBaseWeb.Schemas.{
    AdminUserListResponse,
    AdminUserResponse,
    ErrorResponse,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController
  plug :private_response

  tags(["Installation users"])

  access(:index, scope: :read, superadmin: true)
  access(:show, scope: :read, superadmin: true)

  @denied [
    bad_request: {"An account header was sent", "application/json", ErrorResponse},
    unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
    forbidden: {"Not an admin API key with the scope", "application/json", ErrorResponse}
  ]

  operation(:index,
    operation_id: "listAdminUsers",
    summary: "List the installation's users",
    description: "Every user in email order, with how many accounts each belongs to.",
    "x-goodbase": %{
      kind: "query",
      resource: "admin_users",
      cache: %{persist: false},
      pagination: %{type: "cursor", parameter: "after", next: "next_after"}
    },
    parameters: [
      search: [in: :query, type: :string, description: "Part of the email, in any case"],
      limit: [in: :query, type: :integer, description: "1 to 100, default 50"],
      after: [in: :query, type: :string, description: "The `next_after` of the previous page"]
    ],
    responses:
      [
        ok: {"Users", "application/json", AdminUserListResponse},
        unprocessable_entity:
          {"A malformed parameter", "application/json", ValidationErrorResponse}
      ] ++ @denied
  )

  operation(:show,
    operation_id: "getAdminUser",
    summary: "Get a user",
    description: "One user with their accounts, active or suspended, and roles in each.",
    "x-goodbase": %{kind: "query", resource: "admin_users", cache: %{persist: false}},
    parameters: [
      id_or_email: [
        in: :path,
        type: :string,
        required: true,
        description: "User UUID or exact email"
      ]
    ],
    responses:
      [
        ok: {"User", "application/json", AdminUserResponse},
        not_found: {"No such user", "application/json", ErrorResponse}
      ] ++ @denied
  )

  defp private_response(conn, _), do: put_resp_header(conn, "cache-control", "private, no-store")

  @doc "Lists users."
  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def index(conn, params) do
    with {:ok, search} <- search(params["search"]),
         {:ok, limit} <- limit(params["limit"]),
         {:ok, page} <- Accounts.list_users(search, limit: limit, after: params["after"]) do
      json(conn, %{
        data: Enum.map(page.entries, &AdminJSON.user_row/1),
        next_after: page.next_cursor
      })
    else
      {:error, :invalid_cursor} -> {:error, {:invalid, :after}}
      error -> error
    end
  end

  @doc "Returns one user."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def show(conn, %{"id_or_email" => ref}) do
    case find(ref) do
      %User{} = user -> json(conn, %{data: AdminJSON.user_detail(user)})
      nil -> {:error, :not_found}
    end
  end

  # An ID never holds an "@". Casting to a UUID cannot tell them apart: any
  # 16-byte string, such as a short email, passes as a raw UUID.
  defp find(ref) do
    cond do
      String.contains?(ref, <<0>>) -> nil
      String.contains?(ref, "@") -> Accounts.get_user_by_email(ref)
      true -> Accounts.get_user(ref)
    end
  end

  defp search(nil), do: {:ok, ""}

  defp search(value) when is_binary(value) do
    if String.contains?(value, <<0>>), do: {:error, {:invalid, :search}}, else: {:ok, value}
  end

  defp search(_), do: {:error, {:invalid, :search}}

  defp limit(nil), do: {:ok, 50}

  defp limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {limit, ""} when limit in 1..100 -> {:ok, limit}
      _ -> {:error, {:invalid, :limit}}
    end
  end

  defp limit(_), do: {:error, {:invalid, :limit}}
end
