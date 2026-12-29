defmodule GoodBaseWeb.Api.V1.Admin.FeatureFlagController do
  @moduledoc """
  The installation's feature flags (`GoodBase.FeatureFlags`) for an admin API
  key. `GoodBaseWeb.Api.V1.Admin.FeatureFlagOverrideController` has their
  overrides.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.{Accounts, AdminJSON, FeatureFlags}
  alias GoodBase.FeatureFlags.{Catalog, GroupCatalog, Rollout}

  alias GoodBaseWeb.Schemas.{
    AdminFeatureFlagCreateRequest,
    AdminFeatureFlagEnabledRequest,
    AdminFeatureFlagEvaluationResponse,
    AdminFeatureFlagGroupListResponse,
    AdminFeatureFlagListResponse,
    AdminFeatureFlagResponse,
    AdminFeatureFlagRolloutRequest,
    AdminFeatureFlagUpdateRequest,
    ErrorResponse,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController
  plug :private_response

  tags(["Feature flags"])

  access(:index, scope: :read, superadmin: true)
  access(:show, scope: :read, superadmin: true)
  access(:groups, scope: :read, superadmin: true)
  access(:evaluate, scope: :read, superadmin: true)
  access(:create, scope: :write, superadmin: true)
  access(:update, scope: :write, superadmin: true)
  access(:delete, scope: :write, superadmin: true)
  access(:set_enabled, scope: :write, superadmin: true)
  access(:set_rollout, scope: :write, superadmin: true)

  @query %{kind: "query", resource: "admin_feature_flags", cache: %{persist: false}}
  @mutation %{kind: "mutation", invalidates: ["admin_feature_flags"]}

  @name [name: [in: :path, type: :string, required: true, description: "Flag name"]]
  @flag {"The flag", "application/json", AdminFeatureFlagResponse}
  @denied [
    bad_request: {"An account header was sent", "application/json", ErrorResponse},
    unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
    forbidden: {"Not an admin API key with the scope", "application/json", ErrorResponse}
  ]
  @missing [not_found: {"No such flag", "application/json", ErrorResponse}]
  @invalid [
    unprocessable_entity: {"An invalid field", "application/json", ValidationErrorResponse}
  ]

  operation(:index,
    operation_id: "listAdminFeatureFlags",
    summary: "List feature flags",
    description:
      "Every flag in name order, with those a product declares but nobody has created yet: " <>
        "their `status` is `unconfigured` and their `id` null.",
    "x-goodbase": @query,
    responses: [ok: {"Flags", "application/json", AdminFeatureFlagListResponse}] ++ @denied
  )

  operation(:show,
    operation_id: "getAdminFeatureFlag",
    summary: "Get a feature flag with its overrides",
    "x-goodbase": @query,
    parameters: @name,
    responses: [ok: @flag] ++ @denied ++ @missing
  )

  operation(:groups,
    operation_id: "listAdminFeatureFlagGroups",
    summary: "List the groups a feature flag can target",
    "x-goodbase": %{@query | resource: "admin_feature_flag_groups"},
    responses: [ok: {"Groups", "application/json", AdminFeatureFlagGroupListResponse}] ++ @denied
  )

  operation(:evaluate,
    operation_id: "evaluateAdminFeatureFlag",
    summary: "Evaluate a feature flag",
    description:
      "Whether the flag is on for an account, a user, or a user in an account, and why. " <>
        "Without either, for the installation. A flag that does not exist is off, with the " <>
        "reason `missing`.",
    "x-goodbase": @query,
    parameters:
      @name ++
        [
          account: [in: :query, type: :string, description: "Account slug"],
          user: [in: :query, type: :string, description: "User email"]
        ],
    responses:
      [
        ok: {"The answer", "application/json", AdminFeatureFlagEvaluationResponse},
        unprocessable_entity:
          {"No such account or user", "application/json", ValidationErrorResponse}
      ] ++ @denied
  )

  operation(:create,
    operation_id: "createAdminFeatureFlag",
    summary: "Create a feature flag",
    description: "Off unless `enabled` is true. The name cannot change later.",
    "x-goodbase": @mutation,
    request_body: {"New flag", "application/json", AdminFeatureFlagCreateRequest, required: true},
    responses: [created: @flag] ++ @denied ++ @invalid
  )

  operation(:update,
    operation_id: "updateAdminFeatureFlag",
    summary: "Change a feature flag's description",
    "x-goodbase": @mutation,
    parameters: @name,
    request_body: {"Changes", "application/json", AdminFeatureFlagUpdateRequest, required: true},
    responses: [ok: @flag] ++ @denied ++ @missing ++ @invalid
  )

  operation(:delete,
    operation_id: "deleteAdminFeatureFlag",
    summary: "Delete a feature flag",
    description: "Deletes the flag and all its overrides. Code that checks it sees it off.",
    "x-goodbase": @mutation,
    parameters: @name,
    responses: [no_content: "Deleted"] ++ @denied ++ @missing
  )

  operation(:set_enabled,
    operation_id: "setAdminFeatureFlagEnabled",
    summary: "Switch a feature flag on or off for everyone",
    description: "Keeps its overrides and rollout, which still apply while it is off.",
    "x-goodbase": @mutation,
    parameters: @name,
    request_body: {"State", "application/json", AdminFeatureFlagEnabledRequest, required: true},
    responses: [ok: @flag] ++ @denied ++ @missing ++ @invalid
  )

  operation(:set_rollout,
    operation_id: "setAdminFeatureFlagRollout",
    summary: "Set or clear a feature flag's percentage rollout",
    "x-goodbase": @mutation,
    parameters: @name,
    request_body: {"Rollout", "application/json", AdminFeatureFlagRolloutRequest, required: true},
    responses: [ok: @flag] ++ @denied ++ @missing ++ @invalid
  )

  defp private_response(conn, _), do: put_resp_header(conn, "cache-control", "private, no-store")

  @doc "Lists flags."
  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, _params) do
    json(conn, %{data: Enum.map(FeatureFlags.list_catalog_entries(), &AdminJSON.flag_entry/1)})
  end

  @doc "Returns one flag."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def show(conn, %{"name" => name}) do
    with {:ok, flag} <- FeatureFlags.get_flag_by_name(name), do: respond(conn, flag)
  end

  @doc "Lists the groups a flag can target."
  @spec groups(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def groups(conn, _params),
    do: json(conn, %{data: Enum.map(GroupCatalog.list(), &AdminJSON.flag_group/1)})

  @doc "Evaluates a flag for an account, a user or both."
  @spec evaluate(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def evaluate(conn, %{"name" => name} = params) do
    with {:ok, account} <- target(params, "account", &Accounts.get_account_by_slug/1),
         {:ok, user} <- target(params, "user", &Accounts.get_user_by_email/1) do
      json(conn, %{data: AdminJSON.flag_evaluation(name, account, user)})
    else
      {:invalid, errors} -> invalid(conn, errors)
    end
  end

  defp target(params, name, get) do
    case params[name] do
      nil ->
        {:ok, nil}

      value ->
        found = if is_binary(value) and not String.contains?(value, <<0>>), do: get.(value)
        if found, do: {:ok, found}, else: {:invalid, %{name => ["was not found"]}}
    end
  end

  @doc "Creates a flag."
  @spec create(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def create(conn, _params) do
    attrs = Map.take(conn.body_params, ["name", "description", "enabled"])
    description = Catalog.description(attrs["name"], attrs["description"])

    with {:ok, flag} <-
           FeatureFlags.create_flag(scope(conn), Map.put(attrs, "description", description)) do
      conn |> put_status(:created) |> respond(flag)
    end
  end

  @doc "Changes a flag's description."
  @spec update(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def update(conn, %{"name" => name}) do
    case conn.body_params do
      %{"description" => _} = body ->
        change(conn, name, &FeatureFlags.update_flag(&1, &2, Map.take(body, ["description"])))

      _ ->
        invalid(conn, %{description: ["can't be blank"]})
    end
  end

  @doc "Deletes a flag and its overrides."
  @spec delete(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def delete(conn, %{"name" => name}) do
    with {:ok, flag} <- FeatureFlags.get_flag_by_name(name),
         {:ok, _flag} <- FeatureFlags.delete_flag(scope(conn), flag) do
      send_resp(conn, :no_content, "")
    end
  end

  @doc "Switches a flag on or off."
  @spec set_enabled(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def set_enabled(conn, %{"name" => name}) do
    case conn.body_params do
      %{"enabled" => enabled} when is_boolean(enabled) ->
        change(conn, name, &FeatureFlags.set_enabled(&1, &2, enabled))

      _ ->
        invalid(conn, %{enabled: ["must be true or false"]})
    end
  end

  @doc "Sets or clears a flag's rollout."
  @spec set_rollout(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def set_rollout(conn, %{"name" => name}) do
    with {:ok, type} <- rollout_type(conn.body_params["type"]),
         {:ok, basis_points} <- basis_points(type, conn.body_params["percentage"]) do
      change(conn, name, &FeatureFlags.set_rollout(&1, &2, type, basis_points))
    else
      {:invalid, errors} -> invalid(conn, errors)
    end
  end

  defp rollout_type("none"), do: {:ok, :none}
  defp rollout_type("accounts"), do: {:ok, :accounts}
  defp rollout_type("users"), do: {:ok, :users}
  defp rollout_type("time"), do: {:ok, :time}

  defp rollout_type(_),
    do: {:invalid, %{type: ["must be one of none, accounts, users, time"]}}

  defp basis_points(:none, _percentage), do: {:ok, nil}

  defp basis_points(_type, percentage) do
    case Rollout.parse_percentage(percentage) do
      {:ok, basis_points} -> {:ok, basis_points}
      {:error, message} -> {:invalid, %{percentage: [message]}}
    end
  end

  defp change(conn, name, fun) do
    with {:ok, flag} <- FeatureFlags.get_flag_by_name(name),
         {:ok, flag} <- fun.(scope(conn), flag),
         do: respond(conn, flag)
  end

  defp scope(conn), do: conn.assigns.current_scope
  defp respond(conn, flag), do: json(conn, %{data: AdminJSON.flag(flag)})

  defp invalid(conn, errors),
    do: conn |> put_status(:unprocessable_entity) |> json(%{errors: errors})
end
