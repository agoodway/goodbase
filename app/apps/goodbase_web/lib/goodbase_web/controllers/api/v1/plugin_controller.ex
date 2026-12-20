defmodule GoodBaseWeb.Api.V1.PluginController do
  @moduledoc "Authenticated API transport for account plugin operations and human administration."
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  require Logger

  alias GoodBase.Hooks.Schema
  alias GoodBase.Plugins.{Administration, Surfaces}
  alias GoodBaseWeb.Api.V1.PluginRequest
  alias GoodBaseWeb.Schemas.{ErrorResponse, Plugins, ValidationErrorResponse}

  action_fallback GoodBaseWeb.FallbackController
  plug :private_response
  plug :require_oauth when action in [:installed, :show, :update]

  tags(["Plugins"])
  access(:index, scope: :read, permission: nil)
  access(:read, scope: :read, permission: nil)
  access(:run, scope: :write, permission: nil)
  access(:installed, scope: :read, permission: "plugins:view", service_account: false)
  access(:show, scope: :read, permission: "plugins:view", service_account: false)
  access(:update, scope: :write, permission: "plugins:manage", service_account: false)

  @id [id: [in: :path, type: :string, required: true, description: "Plugin ID"]]
  @operation @id ++
               [
                 operation: [
                   in: :path,
                   type: :string,
                   required: true,
                   description: "Operation ID"
                 ]
               ]
  @errors [
    bad_request: {"Invalid account header", "application/json", ErrorResponse},
    unauthorized: {"Invalid credential", "application/json", ErrorResponse},
    forbidden: {"Insufficient scope or permission", "application/json", ErrorResponse},
    not_found: {"Account or target unavailable", "application/json", ErrorResponse},
    conflict:
      {"Stale generation, revision or conflicting change", "application/json", ErrorResponse},
    unprocessable_entity: {"Invalid fields", "application/json", ValidationErrorResponse},
    too_many_requests: {"Rate limit exceeded", "application/json", ErrorResponse},
    internal_server_error: {"Operation failed", "application/json", ErrorResponse},
    service_unavailable: {"Dependency unavailable", "application/json", ErrorResponse}
  ]

  operation(:index,
    summary: "Discover usable plugins",
    description:
      "Only active API operations permitted for the current membership and their pages are returned. Writes also require api:write.",
    responses: [ok: {"Authorized plugins", "application/json", Plugins.discovery()}] ++ @errors
  )

  operation(:read,
    summary: "Read plugin data",
    description:
      "Requires the active read operation's permission. Supply its non-sensitive scalar inputs as flat query fields, using decimal integers and true or false for booleans.",
    parameters:
      @operation ++
        [
          input: [
            in: :query,
            style: :form,
            explode: true,
            schema: Plugins.values(),
            description: "Flat input fields from discovery"
          ]
        ],
    responses: [ok: {"Current result", "application/json", Plugins.result()}] ++ @errors
  )

  operation(:run,
    summary: "Run a plugin action",
    description:
      "Requires the active write operation's permission and the generation from discovery or read. Do not automatically retry.",
    parameters: @operation,
    request_body: {"Action", "application/json", Plugins.action(), required: true},
    responses: [ok: {"Action result", "application/json", Plugins.result()}] ++ @errors
  )

  operation(:installed,
    summary: "List installed plugins",
    description: "Requires delegated human OAuth and current plugins:view permission.",
    responses: [ok: {"Inventory", "application/json", Plugins.management(:installed)}] ++ @errors
  )

  operation(:show,
    summary: "Inspect a plugin",
    description: "Requires delegated human OAuth and current plugins:view permission.",
    parameters: @id,
    responses: [ok: {"Plugin detail", "application/json", Plugins.management(:show)}] ++ @errors
  )

  operation(:update,
    summary: "Change plugin activation",
    description:
      "Requires delegated human OAuth and current plugins:manage permission. Disable retains configuration and data.",
    parameters: @id,
    request_body: {"Revisioned change", "application/json", Plugins.change(), required: true},
    responses:
      [ok: {"Change receipt", "application/json", Plugins.management(:update)}] ++ @errors
  )

  defp private_response(conn, _), do: put_resp_header(conn, "cache-control", "private, no-store")

  defp require_oauth(%{assigns: %{current_oauth_token: %{}}} = conn, _),
    do: conn

  defp require_oauth(conn, _),
    do: conn |> GoodBaseWeb.FallbackController.call({:error, :forbidden}) |> halt()

  @doc "Lists the current membership's allowed API operations."
  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def index(conn, _) do
    write? = "api:write" in conn.assigns.current_auth.scopes

    respond(conn, Surfaces.visible(conn.assigns.current_scope, :api), fn entries ->
      %{data: for(entry <- entries, write? or entry.reads != [], do: discover(entry, write?))}
    end)
  end

  defp discover(entry, write?) do
    operations =
      for op <- entry.operations,
          write? or op["kind"] == "read",
          do: Map.take(op, ~w(id kind version input output))

    if write? do
      %{entry | operations: operations}
    else
      pages = Enum.map(entry.pages, &%{&1 | actions: []})
      %{entry | operations: operations, actions: [], pages: pages}
    end
  end

  @doc "Dispatches a read using only the path and query."
  @spec read(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def read(conn, _) do
    %{"id" => id, "operation" => op} = conn.path_params
    input = PluginRequest.query(id, op, conn.query_params)

    respond(
      conn,
      Surfaces.read(conn.assigns.current_scope, id, op, input, :api),
      &Function.identity/1
    )
  end

  @doc "Runs a generation-bound action."
  @spec run(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def run(conn, _) do
    %{"id" => id, "operation" => op} = conn.path_params

    with {:ok, generation, input} <- PluginRequest.action(conn.body_params) do
      respond(
        conn,
        Surfaces.write(conn.assigns.current_scope, id, op, generation, input, :api),
        &Function.identity/1
      )
    end
  end

  @doc "Lists the account's redacted inventory."
  @spec installed(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def installed(conn, _) do
    respond(
      conn,
      Administration.list(conn.assigns.current_scope),
      &%{data: Enum.map(&1, fn row -> state(conn, row) end)}
    )
  end

  @doc "Inspects one account binding."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def show(conn, _) do
    respond(
      conn,
      Administration.get(conn.assigns.current_scope, conn.path_params["id"]),
      &%{data: state(conn, &1)}
    )
  end

  @doc "Applies one revision-checked change."
  @spec update(Plug.Conn.t(), map()) :: Plug.Conn.t() | {:error, term()}
  def update(conn, _) do
    with {:ok, change, revision, attrs} <- PluginRequest.change(conn.body_params) do
      scope = conn.assigns.current_scope
      id = conn.path_params["id"]

      result =
        case change do
          "enable" -> Administration.enable(scope, id, attrs, revision)
          "configure" -> Administration.configure(scope, id, attrs, revision)
          "disable" -> Administration.disable(scope, id, revision)
        end

      change_response(conn, result)
    end
  end

  defp state(conn, row) do
    write? = "api:write" in conn.assigns.current_oauth_token.scopes
    form = GoodBaseWeb.PluginPresentation.management(conn.assigns.current_scope, row, write?)

    credentials =
      for slot <- form.secrets do
        choices =
          for {label, version} <- slot.choices || [],
              form.editable,
              do: %{label: label, version: version}

        %{slot | choices: choices}
      end

    fields = if GoodBaseWeb.PluginForm.supported?(form.fields), do: form.fields, else: []

    row
    |> Map.take(
      ~w(mode host_managed plugin_id enabled revision generation status contract_id settings_version settings capabilities secret_slots installed)a
    )
    |> Map.merge(%{
      editable: form.editable,
      can_disable: form.disable,
      fields: fields,
      credentials: credentials
    })
    |> Map.update!(:status, fn
      {:blocked, _} -> :blocked
      status -> status
    end)
  end

  defp change_response(conn, {:error, %{path: path, code: code}})
       when is_list(path) and
              code in [:fields, :unknown, :dependency, :type, :required, :range, :invalid] do
    field = Enum.join(["config" | path], ".")
    invalid(conn, field, Atom.to_string(code))
  end

  defp change_response(conn, {:error, :invalid_state}),
    do: invalid(conn, "change", "invalid state")

  defp change_response(conn, {:error, :incompatible}),
    do: invalid(conn, "config", "incompatible contract")

  defp change_response(conn, result) do
    respond(conn, result, &%{data: Map.take(&1, [:plugin_id, :enabled, :revision, :generation])})
  end

  defp respond(conn, {:ok, result}, render), do: json(conn, render.(result))
  defp respond(_, {:error, :not_found}, _), do: {:error, :not_found}

  defp respond(_, {:error, reason}, _) when reason in [:unauthorized, :forbidden],
    do: {:error, :forbidden}

  defp respond(_, {:error, reason}, _) when reason in [:stale, :conflict], do: {:error, :conflict}
  defp respond(_, {:error, :invalid_input}, _), do: {:error, {:invalid, :input}}
  defp respond(conn, {:error, {:unavailable, _}}, _), do: unavailable(conn)
  defp respond(conn, {:error, :unavailable}, _), do: unavailable(conn)

  defp respond(conn, {:error, :callback_failed}, _),
    do: failure(conn, 500, "Plugin operation failed")

  defp respond(_, {:error, _policy_reason}, _), do: {:error, :forbidden}

  defp invalid(conn, field, message),
    do: conn |> put_status(422) |> json(%{errors: %{field => [message]}})

  defp unavailable(conn), do: failure(conn, 503, "Plugin unavailable")

  defp failure(conn, status, detail) do
    Logger.warning(detail,
      account_id: conn.assigns.current_scope.account.id,
      plugin_id: identifier(conn.path_params["id"]),
      plugin_operation: identifier(conn.path_params["operation"]),
      action: action_name(conn)
    )

    conn |> put_status(status) |> json(%{errors: %{detail: detail}})
  end

  defp identifier(value), do: if(Schema.id?(value), do: value)
end
