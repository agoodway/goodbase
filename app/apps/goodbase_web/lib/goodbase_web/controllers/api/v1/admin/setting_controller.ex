defmodule GoodBaseWeb.Api.V1.Admin.SettingController do
  @moduledoc """
  The installation's settings (`GoodBase.Settings`) for an admin API key.

  Responses hold `"[REDACTED]"` for secret and `redact: true` settings.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.{AdminJSON, Settings}
  alias GoodBase.Settings.{Catalog, Setting}

  alias GoodBaseWeb.Schemas.{
    AdminSettingListResponse,
    AdminSettingResponse,
    AdminSettingsUpdateRequest,
    AdminSettingsUpdateResponse,
    ErrorResponse,
    ValidationErrorResponse
  }

  action_fallback GoodBaseWeb.FallbackController
  plug :private_response

  tags(["Installation settings"])

  access(:index, scope: :read, superadmin: true)
  access(:show, scope: :read, superadmin: true)
  access(:update, scope: :write, superadmin: true)

  @denied [
    bad_request: {"An account header was sent", "application/json", ErrorResponse},
    unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
    forbidden: {"Not an admin API key with the scope", "application/json", ErrorResponse}
  ]

  operation(:index,
    operation_id: "listAdminSettings",
    summary: "List the installation's settings",
    description: "Settings grouped by source, with where each value comes from.",
    "x-goodbase": %{kind: "query", resource: "admin_settings", cache: %{persist: false}},
    parameters: [
      source: [in: :query, type: :string, description: "Only this source's, such as `auth`"]
    ],
    responses:
      [
        ok: {"Settings", "application/json", AdminSettingListResponse},
        unprocessable_entity: {"No such source", "application/json", ValidationErrorResponse}
      ] ++ @denied
  )

  operation(:show,
    operation_id: "getAdminSetting",
    summary: "Get a setting",
    "x-goodbase": %{kind: "query", resource: "admin_settings", cache: %{persist: false}},
    parameters: [
      key: [
        in: :path,
        type: :string,
        required: true,
        description: "Setting key, such as `debug_log:enabled`"
      ]
    ],
    responses:
      [
        ok: {"Setting", "application/json", AdminSettingResponse},
        not_found: {"No such setting", "application/json", ErrorResponse}
      ] ++ @denied
  )

  operation(:update,
    operation_id: "updateAdminSettings",
    summary: "Change settings",
    description:
      "Saves every change, or none when one is invalid. Each change is recorded in the audit log.",
    "x-goodbase": %{kind: "mutation", invalidates: ["admin_settings"]},
    request_body: {"Changes", "application/json", AdminSettingsUpdateRequest, required: true},
    responses:
      [
        ok: {"The changed settings", "application/json", AdminSettingsUpdateResponse},
        conflict:
          {"An environment variable locked a setting meanwhile", "application/json",
           ErrorResponse},
        unprocessable_entity:
          {"Messages by setting key, or `detail` when the settings do not fit together",
           "application/json", ValidationErrorResponse}
      ] ++ @denied
  )

  defp private_response(conn, _), do: put_resp_header(conn, "cache-control", "private, no-store")

  @doc "Lists settings by source."
  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, params) do
    grouped = Catalog.grouped()

    case params["source"] do
      nil -> json(conn, %{data: Enum.map(grouped, &AdminJSON.settings_source/1)})
      key -> source(conn, grouped, key)
    end
  end

  defp source(conn, grouped, key) do
    case Enum.filter(grouped, fn {source, _} -> source.key() == key end) do
      [] ->
        known = Enum.map_join(grouped, ", ", fn {source, _} -> source.key() end)
        invalid(conn, %{source: ["must be one of #{known}"]})

      sources ->
        json(conn, %{data: Enum.map(sources, &AdminJSON.settings_source/1)})
    end
  end

  @doc "Returns one setting."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, :not_found}
  def show(conn, %{"key" => key}) do
    case Catalog.fetch(key) do
      {:ok, setting} -> json(conn, %{data: AdminJSON.setting(setting)})
      :error -> {:error, :not_found}
    end
  end

  @doc "Saves and resets settings together."
  @spec update(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def update(conn, _params) do
    with {:ok, changes} <- changes(conn.body_params),
         :ok <- check(changes),
         :ok <- Settings.put_many(changes, conn.assigns.current_scope) do
      settings = for {key, _} <- changes, do: key |> Catalog.fetch!() |> AdminJSON.setting()
      json(conn, %{data: settings})
    else
      {:invalid, errors} -> invalid(conn, errors)
      {:error, message} when is_binary(message) -> invalid(conn, %{detail: message})
      {:error, :locked} -> {:error, :conflict}
      error -> error
    end
  end

  defp changes(body) do
    values = Map.get(body, "setting_values", %{})
    reset = Map.get(body, "reset", [])

    cond do
      not is_map(values) ->
        {:invalid, %{setting_values: ["must be an object of setting keys and values"]}}

      not (is_list(reset) and Enum.all?(reset, &is_binary/1)) ->
        {:invalid, %{reset: ["must be a list of setting keys"]}}

      values == %{} and reset == [] ->
        {:invalid, %{detail: "Send setting_values, reset or both."}}

      (both = Enum.filter(reset, &is_map_key(values, &1))) != [] ->
        {:invalid, Map.new(both, &{&1, ["is both set and reset"]})}

      true ->
        {:ok, Enum.to_list(values) ++ Enum.map(Enum.uniq(reset), &{&1, :reset})}
    end
  end

  # put_many/2 stops at the first problem and does not name its setting.
  defp check(changes) do
    errors =
      for {key, raw} <- changes, message = problem(Catalog.fetch(key), raw), into: %{} do
        {key, [message]}
      end

    if errors == %{}, do: :ok, else: {:invalid, errors}
  end

  defp problem(:error, _raw), do: "is not a setting"

  defp problem({:ok, %Setting{} = setting}, raw) do
    cond do
      Settings.locked?(setting) ->
        "is locked by the #{setting.env} environment variable"

      raw == :reset ->
        nil

      true ->
        case Setting.cast(setting, raw) do
          {:ok, _} -> nil
          {:error, message} -> message
        end
    end
  end

  defp invalid(conn, errors),
    do: conn |> put_status(:unprocessable_entity) |> json(%{errors: errors})
end
