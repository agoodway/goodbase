defmodule GoodBaseWeb.Api.V1.Admin.FeatureFlagOverrideController do
  @moduledoc """
  Forces a feature flag on or off for one account, user or group, for an
  admin API key.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.{Accounts, AdminJSON, FeatureFlags}

  alias GoodBaseWeb.Schemas.{
    AdminFeatureFlagEnabledRequest,
    AdminFeatureFlagResponse,
    ErrorResponse,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController
  plug :private_response

  tags(["Feature flags"])

  access(:set_account, scope: :write, superadmin: true)
  access(:clear_account, scope: :write, superadmin: true)
  access(:set_user, scope: :write, superadmin: true)
  access(:clear_user, scope: :write, superadmin: true)
  access(:set_group, scope: :write, superadmin: true)
  access(:clear_group, scope: :write, superadmin: true)

  @mutation %{kind: "mutation", invalidates: ["admin_feature_flags"]}
  @name [name: [in: :path, type: :string, required: true, description: "Flag name"]]
  @slug [slug: [in: :path, type: :string, required: true, description: "Account slug"]]
  @email [email: [in: :path, type: :string, required: true, description: "User email"]]
  @key [key: [in: :path, type: :string, required: true, description: "Group key"]]
  @body {"State", "application/json", AdminFeatureFlagEnabledRequest, required: true}

  @responses [
    ok: {"The flag with its overrides", "application/json", AdminFeatureFlagResponse},
    bad_request: {"An account header was sent", "application/json", ErrorResponse},
    unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
    forbidden: {"Not an admin API key with the scope", "application/json", ErrorResponse},
    not_found: {"No such flag, account or user", "application/json", ErrorResponse}
  ]
  @invalid [
    unprocessable_entity:
      {"An invalid state or an unknown group", "application/json", ValidationErrorResponse}
  ]

  operation(:set_account,
    operation_id: "setAdminFeatureFlagAccount",
    summary: "Force a feature flag on or off for an account",
    "x-goodbase": @mutation,
    parameters: @name ++ @slug,
    request_body: @body,
    responses: @responses ++ @invalid
  )

  operation(:clear_account,
    operation_id: "clearAdminFeatureFlagAccount",
    summary: "Clear an account's override of a feature flag",
    "x-goodbase": @mutation,
    parameters: @name ++ @slug,
    responses: @responses
  )

  operation(:set_user,
    operation_id: "setAdminFeatureFlagUser",
    summary: "Force a feature flag on or off for a user",
    description: "Wins over the overrides of the user's account and groups.",
    "x-goodbase": @mutation,
    parameters: @name ++ @email,
    request_body: @body,
    responses: @responses ++ @invalid
  )

  operation(:clear_user,
    operation_id: "clearAdminFeatureFlagUser",
    summary: "Clear a user's override of a feature flag",
    "x-goodbase": @mutation,
    parameters: @name ++ @email,
    responses: @responses
  )

  operation(:set_group,
    operation_id: "setAdminFeatureFlagGroup",
    summary: "Force a feature flag on or off for a group",
    "x-goodbase": @mutation,
    parameters: @name ++ @key,
    request_body: @body,
    responses: @responses ++ @invalid
  )

  operation(:clear_group,
    operation_id: "clearAdminFeatureFlagGroup",
    summary: "Clear a group's override of a feature flag",
    description: "Also for a group the product no longer declares.",
    "x-goodbase": @mutation,
    parameters: @name ++ @key,
    responses: @responses
  )

  defp private_response(conn, _), do: put_resp_header(conn, "cache-control", "private, no-store")

  @doc "Forces a flag for an account."
  @spec set_account(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def set_account(conn, params) do
    set(conn, params, account(params), &FeatureFlags.set_account_override/4)
  end

  @doc "Clears an account's override."
  @spec clear_account(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def clear_account(conn, params) do
    clear(conn, params, account(params), &FeatureFlags.remove_account(&1, &2, &3.id))
  end

  @doc "Forces a flag for a user."
  @spec set_user(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def set_user(conn, params) do
    set(conn, params, user(params), &FeatureFlags.set_user_override/4)
  end

  @doc "Clears a user's override."
  @spec clear_user(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def clear_user(conn, params) do
    clear(conn, params, user(params), &FeatureFlags.remove_user_override(&1, &2, &3.id))
  end

  @doc "Forces a flag for a group."
  @spec set_group(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def set_group(conn, params) do
    set(conn, params, {:ok, params["key"]}, &FeatureFlags.set_group_override/4)
  end

  @doc "Clears a group's override."
  @spec clear_group(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def clear_group(conn, params) do
    clear(conn, params, group(params), &FeatureFlags.remove_group_override/3)
  end

  defp set(conn, %{"name" => name}, target, fun) do
    with {:ok, flag} <- FeatureFlags.get_flag_by_name(name),
         {:ok, target} <- target,
         {:ok, enabled} <- enabled(conn.body_params),
         {:ok, _} <- fun.(conn.assigns.current_scope, flag, target, enabled) do
      json(conn, %{data: AdminJSON.flag(flag)})
    else
      {:missing, kind} -> missing(conn, kind)
      {:invalid, errors} -> conn |> put_status(422) |> json(%{errors: errors})
      error -> error
    end
  end

  defp clear(conn, %{"name" => name}, target, fun) do
    with {:ok, flag} <- FeatureFlags.get_flag_by_name(name),
         {:ok, target} <- target,
         :ok <- fun.(conn.assigns.current_scope, flag, target) do
      json(conn, %{data: AdminJSON.flag(flag)})
    else
      {:missing, kind} -> missing(conn, kind)
      error -> error
    end
  end

  # Names what is missing, as the path holds two things that can be.
  defp missing(conn, kind),
    do: conn |> put_status(:not_found) |> json(%{errors: %{detail: "No such #{kind}"}})

  defp account(%{"slug" => slug}), do: find("account", slug, &Accounts.get_account_by_slug/1)
  defp user(%{"email" => email}), do: find("user", email, &Accounts.get_user_by_email/1)
  defp group(%{"key" => key}), do: find("group", key, & &1)

  defp find(kind, ref, get) do
    case not String.contains?(ref, <<0>>) && get.(ref) do
      missing when missing in [nil, false] -> {:missing, kind}
      found -> {:ok, found}
    end
  end

  defp enabled(%{"enabled" => enabled}) when is_boolean(enabled), do: {:ok, enabled}
  defp enabled(_), do: {:invalid, %{enabled: ["must be true or false"]}}
end
