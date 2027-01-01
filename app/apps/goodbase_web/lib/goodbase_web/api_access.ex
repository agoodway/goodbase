defmodule GoodBaseWeb.ApiAccess do
  @moduledoc """
  Who may call each JSON API action: the same rule an MCP tool declares.

      defmodule MyAppWeb.Api.InvoiceController do
        use GoodBaseWeb, :controller
        use GoodBaseWeb.ApiAccess

        access :index, scope: :read, permission: "invoices:view"
        access :create, scope: :write, permission: "invoices:create"
        ...
      end

  - `public: true` alone explicitly permits anonymous access. Otherwise:
  - `scope:` is required: `:read` needs a credential with `api:read`, `:write`
    needs `api:write`. Write does not imply read.
  - `permission:` is required: a permission name from the
    `GoodBase.Authorization` catalog, or `nil` for any member of the account.
  - `service_account:` says whether a service account may call the action. An
    action with a permission accepts one unless it says `false`. An action with
    `permission: nil` refuses one unless it says `true`.
  - `superadmin_login: true` replaces `permission:`. It admits only a
    superadmin's own OAuth login, for any active account named in
    `X-Goodbase-Account`. It assigns that account but leaves `:current_scope`
    without one, so the login gains no account permission. The action decides
    what the login may read.

  `use GoodBaseWeb.ApiAccess` adds this module as a plug to the controller,
  after the plugs above it. It runs after `GoodBaseWeb.Plugs.ApiAuth` has
  authenticated the credential, and answers 403 when the credential lacks the
  scope or the caller lacks the permission, with the same body the API's other
  403s have.
  A missing scope also gets a `WWW-Authenticate` header naming it, as an MCP
  request does. On success it assigns `:api_access_rule`. It answers 503, as
  `GoodBaseWeb.Plugs.ApiAuth` does, when the database cannot say whether the
  caller has access.

  `validate_routes/1` checks, when `:goodbase_web` starts, that every API
  route that takes a key has a rule and that every permission named is in the
  catalog, as `GoodBase.MCP.Policy` checks MCP tools when the server starts.
  An action without a rule raises at request time too, so it cannot run
  unchecked.
  """
  @behaviour Plug

  import Plug.Conn
  import Phoenix.Controller, only: [json: 2, put_view: 2, render: 2]

  alias GoodBase.{AccountContext, Audit, Authorization}
  alias GoodBase.AccountProfiles.Store
  alias GoodBase.Accounts.{Account, AdminApiKey, Scope}
  alias GoodBase.Authorization.Rule
  alias GoodBase.Oauth.ScopeCatalog
  alias GoodBase.Plugins.Access
  alias GoodBaseWeb.AccountProfiles.{ApiMeter, ApiOperations}

  @channel "api"
  @account_header "x-goodbase-account"
  @database_errors [DBConnection.ConnectionError, Postgrex.Error]

  @doc false
  defmacro __using__(_opts) do
    quote do
      import GoodBaseWeb.ApiAccess, only: [access: 2]

      Module.register_attribute(__MODULE__, :goodbase_api_access, accumulate: true)
      @before_compile GoodBaseWeb.ApiAccess

      plug GoodBaseWeb.ApiAccess
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    rules = env.module |> Module.get_attribute(:goodbase_api_access) |> Enum.reverse()

    case rules -- Enum.uniq_by(rules, &elem(&1, 0)) do
      [] ->
        :ok

      [dup | _] ->
        raise ArgumentError, "access #{inspect(elem(dup, 0))} is declared more than once"
    end

    quote do
      @doc false
      def __api_access__, do: unquote(Macro.escape(rules))

      defoverridable action: 2

      def action(%{private: %{plugin_registration: _}} = conn, opts) do
        GoodBaseWeb.ApiAccess.plugin_action(conn, fn conn -> super(conn, opts) end)
      end

      def action(conn, opts), do: super(conn, opts)
    end
  end

  @doc """
  Declares who may call `action`, an action of this controller. See the
  module doc. Raises `ArgumentError` at compile time when an option is
  missing or invalid.
  """
  defmacro access(action, opts) do
    unless is_atom(action) do
      raise ArgumentError,
            "access/2 expects an action name and options, as in " <>
              ~s|access :index, scope: :read, permission: "things:view"|
    end

    declaration =
      case opts do
        [public: true] ->
          {action, :public}

        _ ->
          {scope, permission, rule_opts} =
            Rule.validate_options!("access #{inspect(action)}", opts)

          {action, scope, permission, rule_opts}
      end

    quote do
      @goodbase_api_access unquote(Macro.escape(declaration))
    end
  end

  @doc """
  The rules `controller` declares, by action, or `nil` for a controller that
  does not use this module.
  """
  @spec rules(module()) :: %{atom() => Rule.t() | :public} | nil
  def rules(controller) do
    if Code.ensure_loaded?(controller) and function_exported?(controller, :__api_access__, 0) do
      Map.new(controller.__api_access__(), fn
        {action, :public} ->
          {action, :public}

        {action, scope, permission, opts} ->
          {action, Rule.new(@channel, scope, permission, opts)}

        {action, scope, permission} ->
          {action, Rule.new(@channel, scope, permission)}
      end)
    end
  end

  @doc "The rule for `action` of `controller`, or `nil`."
  @spec rule(module(), atom()) :: Rule.t() | :public | nil
  def rule(controller, action), do: controller |> rules() |> Kernel.||(%{}) |> Map.get(action)

  ## Checking routes

  # Upstream's open API routes: the spec, its viewer, the CORS preflight and
  # the forward to the user app's router. Every other API route takes a key.
  @open_plugs [
    OpenApiSpex.Plug.RenderSpec,
    OpenApiSpex.Plug.SwaggerUI,
    GoodBaseWeb.ApiCors,
    GoodBaseWeb.ApiRouter
  ]

  @doc """
  The API routes that take a key: upstream's under `/api/v1` other than the
  spec, its viewer and the CORS preflight, then every reachable route of the
  user app's router (see `GoodBaseWeb.ApiRouter`).
  """
  @spec keyed_routes() :: [map()]
  def keyed_routes do
    upstream =
      Enum.filter(GoodBaseWeb.Router.__routes__(), fn route ->
        String.starts_with?(route.path, "/api/v1/") and route.plug not in @open_plugs
      end)

    upstream ++ GoodBaseWeb.ApiRouter.routes()
  end

  @doc """
  Checks `routes` (by default `keyed_routes/0`). Every route must reach a
  controller that uses this module and declares a rule for its action,
  naming a permission in the catalog.

  Which pipeline a route goes through is not recorded once the router is
  compiled, so it is not checked here. A route that skips
  `:api_authenticated` still fails safe: this plug answers 401 when no key
  was authenticated.

  Returns `:ok` or an error naming the first problem. Never raises.
  """
  @spec validate_routes([map()]) :: :ok | {:error, String.t()}
  def validate_routes(routes \\ keyed_routes()) do
    Enum.find_value(routes, :ok, fn route ->
      case check_route(route) do
        :ok -> nil
        {:error, _message} = error -> error
      end
    end)
  end

  @doc "`validate_routes/1`, raising `ArgumentError` on a problem."
  @spec validate_routes!([map()]) :: :ok
  def validate_routes!(routes \\ keyed_routes()) do
    case validate_routes(routes) do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp check_route(%{plug: controller, plug_opts: action} = route) do
    where = "#{route.verb |> to_string() |> String.upcase()} #{route.path}"

    with :ok <- check_uses_access(controller, where),
         {:ok, rule} <- fetch_rule(controller, action, where),
         :ok <- check_scope(rule, where) do
      check_permission(controller, action, rule)
    end
  end

  defp check_uses_access(controller, where) do
    if rules(controller),
      do: :ok,
      else:
        {:error,
         "#{where} goes to #{inspect(controller)}, which does not `use GoodBaseWeb.ApiAccess`"}
  end

  defp fetch_rule(controller, action, where) do
    case rule(controller, action) do
      nil ->
        {:error,
         "#{where} goes to #{inspect(controller)}.#{action}, which has no access rule; " <>
           "add access #{inspect(action)}, scope: ..., permission: ..."}

      rule ->
        {:ok, rule}
    end
  end

  defp check_scope(:public, _where), do: :ok

  defp check_scope(rule, where) do
    targets =
      cond do
        rule.superadmin -> [:admin_api_key]
        rule.cross_account -> [:api, :admin_api_key]
        true -> [:api]
      end

    targets =
      if Rule.accepts_service_account?(rule),
        do: [:service_credential | targets],
        else: targets

    if Enum.any?(targets, &(rule.scope in ScopeCatalog.names(&1))),
      do: :ok,
      else: {:error, "#{where} needs unknown API scope #{inspect(rule.scope)}"}
  end

  defp check_permission(_, _, :public), do: :ok

  defp check_permission(controller, action, rule) do
    if Rule.unknown_permission?(rule),
      do:
        {:error,
         "#{inspect(controller)}.#{action} needs permission #{inspect(rule.permission)}, " <>
           "which is not in the GoodBase.Authorization catalog"},
      else: :ok
  end

  ## Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    controller = Phoenix.Controller.controller_module(conn)
    action = Phoenix.Controller.action_name(conn)

    rule =
      rule(controller, action) ||
        raise ArgumentError,
              "#{inspect(controller)}.#{action} has no access rule; " <>
                "add access #{inspect(action)}, scope: ..., permission: ..."

    check_access(conn, fn ->
      conn
      |> authorize(rule)
      |> pin_plugin()
      |> enforce_account_policy(controller, action, rule)
    end)
  end

  # Only for access checks. A controller action's own failures must stay its own.
  defp check_access(conn, check) do
    check.()
  rescue
    _ in @database_errors -> unavailable(conn)
  end

  defp pin_plugin(%{halted: true} = conn), do: conn

  defp pin_plugin(
         %{private: %{plugin_registration: row}, assigns: %{api_access_rule: %{permission: nil}}} =
           conn
       ) do
    case GoodBaseWeb.ApiRouter.pin_action(conn, row) do
      {:ok, ref} -> assign(conn, :plugin_access, ref)
      _ -> error(conn, :forbidden, :"403")
    end
  end

  defp pin_plugin(%{private: %{plugin_registration: row}} = conn) do
    case Access.authorize(
           conn.assigns.current_scope,
           row,
           conn.assigns.api_access_rule.permission
         ) do
      {:ok, ref} -> assign(conn, :plugin_access, ref)
      _ -> error(conn, :forbidden, :"403")
    end
  end

  defp pin_plugin(conn), do: conn

  @doc "Marks a plugin write response for a single clean-transaction retry before flushing."
  @spec retry_write(Plug.Conn.t()) :: Plug.Conn.t()
  def retry_write(conn), do: put_private(conn, :plugin_write_retry, true)

  @doc "Recheck the pinned activation after controller plugs and hold its lock through writes."
  @spec plugin_action(Plug.Conn.t(), (Plug.Conn.t() -> Plug.Conn.t()) | (-> Plug.Conn.t())) ::
          Plug.Conn.t()
  def plugin_action(conn, action) do
    call_action =
      if is_function(action, 1), do: action, else: fn _ -> action.() end

    case conn.assigns.api_access_rule do
      %{permission: nil} ->
        conn |> check_access(fn -> recheck_member(conn) end) |> run_admitted(call_action)

      %{scope: "api:write", permission: permission} ->
        plugin_write(conn, permission, call_action, 1)

      _ ->
        if Access.current?(conn.assigns.plugin_access),
          do: call_action.(conn),
          else: error(conn, :forbidden, :"403")
    end
  end

  defp recheck_member(conn) do
    if GoodBaseWeb.ApiRouter.pin_action(conn, conn.private.plugin_registration) ==
         {:ok, conn.assigns.plugin_access},
       do: conn,
       else: error(conn, :forbidden, :"403")
  end

  defp run_admitted(%{halted: true} = conn, _action), do: conn
  defp run_admitted(conn, action), do: action.(conn)

  defp plugin_write(conn, permission, action, retries) do
    started = :counters.new(1, [])

    run = fn conn ->
      :counters.add(started, 1, 1)
      action.(conn)
    end

    try do
      write_transaction(conn, permission, action, run, retries)
    rescue
      error in @database_errors ->
        # Once the action has run, the failure is not about access.
        if :counters.get(started, 1) == 0,
          do: unavailable(conn),
          else: reraise(error, __STACKTRACE__)
    end
  end

  defp write_transaction(conn, permission, action, run, retries) do
    row = conn.private.plugin_registration
    resource = %{plugin_id: row.plugin_id, operation: row.capability, channel: row.kind}
    scope = conn.assigns.current_scope
    buffered = __MODULE__.BufferedAdapter.wrap(conn)
    check = fn _ -> checked_write(conn.assigns.plugin_access, buffered, run) end

    case Authorization.permission_transaction(scope, permission, resource, check) do
      {:ok, response} ->
        __MODULE__.BufferedAdapter.flush(response)

      {:error, {:retry, _response}} when retries > 0 ->
        plugin_write(conn, permission, action, retries - 1)

      {:error, {:retry, response}} ->
        __MODULE__.BufferedAdapter.flush(response)

      {:error, {:response, response}} ->
        __MODULE__.BufferedAdapter.flush(response)

      {:error, _} ->
        error(conn, :forbidden, :"403")
    end
  end

  defp checked_write(ref, conn, action) do
    if Access.current?(ref) do
      case action.(conn) do
        %Plug.Conn{private: %{plugin_write_retry: true}} = response ->
          {:error, {:retry, response}}

        %Plug.Conn{status: status} = response when status >= 400 ->
          {:error, {:response, response}}

        response ->
          {:ok, response}
      end
    else
      {:error, :stale}
    end
  end

  defp enforce_account_policy(%{halted: true} = conn, _, _, _), do: conn

  defp enforce_account_policy(conn, controller, action, rule) do
    if ApiOperations.classify(rule) in [:account, :cross_account] do
      at = DateTime.utc_now()
      op = ApiOperations.descriptor(controller, action, rule)
      layers = Store.layers(conn.assigns.current_scope.account.id, at)

      if ApiOperations.credential?(conn, controller, action) and
           ApiOperations.exposed?(op, layers),
         do: ApiMeter.charge(conn, at),
         else: error(conn, :forbidden, :"403")
    else
      conn
    end
  end

  defp authorize(conn, :public), do: assign(conn, :api_access_rule, :public)

  defp authorize(%{assigns: %{current_scope: %Scope{} = scope}} = conn, rule) do
    cond do
      Scope.external_service?(scope) -> authorize_service(conn, rule, scope)
      service_identity?(scope) -> error(conn, :unauthorized, :"401")
      true -> authorize_person(conn, rule, scope)
    end
  end

  defp authorize(conn, _rule), do: error(conn, :unauthorized, :"401")

  # A service account mixed with a person or bound to an execution is nobody here.
  defp service_identity?(scope) do
    not (is_nil(scope.service_account) and is_nil(scope.service_credential) and
           is_nil(scope.execution))
  end

  defp authorize_service(conn, rule, scope) do
    cond do
      not Rule.accepts_service_account?(rule) ->
        error(conn, :forbidden, :"403")

      not Rule.scope_granted?(rule, scope.service_credential.scopes) ->
        insufficient_scope(conn, rule.scope)

      not Rule.permitted?(rule, scope) ->
        error(conn, :forbidden, :"403")

      true ->
        assign(conn, :api_access_rule, rule)
    end
  end

  defp authorize_person(conn, rule, scope) do
    case conn.assigns do
      %{current_admin_api_key: %AdminApiKey{} = key} ->
        authorize_admin_key(conn, rule, key, scope)

      %{current_oauth_token: %{scopes: scopes}} ->
        authorize_oauth_token(conn, rule, scopes, scope)

      _unauthenticated ->
        error(conn, :unauthorized, :"401")
    end
  end

  defp authorize_oauth_token(conn, %Rule{superadmin: true}, _scopes, _scope) do
    error(conn, :forbidden, :"403")
  end

  defp authorize_oauth_token(conn, %Rule{user_scoped: true} = rule, scopes, _scope) do
    cond do
      not Rule.scope_granted?(rule, scopes) ->
        insufficient_scope(conn, rule.scope)

      get_req_header(conn, @account_header) != [] ->
        json_error(
          conn,
          :bad_request,
          "X-Goodbase-Account header is not allowed on user-scoped endpoints"
        )

      true ->
        assign(conn, :api_access_rule, rule)
    end
  end

  # Refuse everyone else before the lookup, so nobody can probe for accounts.
  defp authorize_oauth_token(conn, %Rule{superadmin_login: true} = rule, scopes, scope) do
    with {:scope, true} <- {:scope, Rule.scope_granted?(rule, scopes)},
         {:permitted, true} <- {:permitted, Rule.permitted?(%{rule | registration: nil}, scope)},
         {:ok, %Account{} = account} <- resolve_target_account(conn) do
      conn
      |> assign(:current_account, account)
      |> assign(:api_access_rule, rule)
    else
      {:scope, false} -> insufficient_scope(conn, rule.scope)
      {:permitted, false} -> error(conn, :forbidden, :"403")
      {:error, status, detail} -> json_error(conn, status, detail)
    end
  end

  defp authorize_oauth_token(conn, %Rule{} = rule, scopes, scope) do
    with {:scope, true} <- {:scope, Rule.scope_granted?(rule, scopes)},
         {:ok, %Account{} = account} <- resolve_target_account(conn),
         {:member, {:ok, account_scope}} <- {:member, Authorization.load_scope(scope, account)},
         {:permitted, true} <- {:permitted, Rule.permitted?(rule, account_scope)} do
      conn
      |> assign(:current_account, account)
      |> assign(:current_account_user, account_scope.account_user)
      |> assign(:current_scope, account_scope)
      |> assign(:api_access_rule, rule)
    else
      {:scope, false} -> insufficient_scope(conn, rule.scope)
      {:member, _} -> json_error(conn, :not_found, "Account not found")
      {:permitted, false} -> error(conn, :forbidden, :"403")
      {:error, status, detail} -> json_error(conn, status, detail)
    end
  end

  defp authorize_admin_key(conn, %Rule{superadmin: true} = rule, api_key, scope) do
    cond do
      not Rule.scope_granted?(rule, api_key.scopes) ->
        insufficient_scope(conn, rule.scope)

      get_req_header(conn, @account_header) != [] ->
        json_error(
          conn,
          :bad_request,
          "X-Goodbase-Account header is not allowed on installation-wide endpoints"
        )

      not Rule.permitted?(rule, scope) ->
        error(conn, :forbidden, :"403")

      true ->
        assign(conn, :api_access_rule, rule)
    end
  end

  defp authorize_admin_key(
         conn,
         %Rule{cross_account: true} = rule,
         %AdminApiKey{cross_account: true} = api_key,
         scope
       ) do
    with {:scope, true} <- {:scope, Rule.scope_granted?(rule, api_key.scopes)},
         {:ok, %Account{} = account} <- resolve_target_account(conn),
         scoped = Scope.with_admin_account(scope, account),
         {:permitted, true} <- {:permitted, Rule.permitted?(rule, scoped)} do
      Audit.put_request_metadata(%{
        "admin_api_key" => %{
          "api_key_id" => api_key.id,
          "issuer_user_id" => scope.user.id,
          "cross_account" => true,
          "target_account_id" => account.id
        }
      })

      conn
      |> assign(:current_account, account)
      |> assign(:current_scope, scoped)
      |> assign(:api_access_rule, rule)
    else
      {:scope, false} -> insufficient_scope(conn, rule.scope)
      {:permitted, false} -> error(conn, :forbidden, :"403")
      {:error, status, detail} -> json_error(conn, status, detail)
    end
  end

  defp authorize_admin_key(conn, _rule, _api_key, _scope) do
    error(conn, :forbidden, :"403")
  end

  defp resolve_target_account(conn) do
    case get_req_header(conn, @account_header) do
      [] -> {:error, :bad_request, "Missing X-Goodbase-Account header"}
      [_, _ | _] -> {:error, :bad_request, "Duplicate X-Goodbase-Account header"}
      [slug] -> lookup_target_account(slug)
    end
  end

  defp lookup_target_account(slug) do
    with {:valid, true} <- {:valid, Account.valid_slug?(slug)},
         {:ok, %Account{} = account} <- AccountContext.get_active_account_by_slug(slug) do
      {:ok, account}
    else
      {:valid, false} -> {:error, :bad_request, "Invalid X-Goodbase-Account header"}
      {:error, :not_found} -> {:error, :not_found, "Account not found"}
    end
  end

  # RFC 6750: the token is valid but lacks the scope the request needs.
  defp insufficient_scope(conn, scope) do
    conn
    |> put_resp_header(
      "www-authenticate",
      ~s|Bearer error="insufficient_scope", scope="#{scope}"|
    )
    |> error(:forbidden, :"403")
  end

  defp unavailable(conn), do: json_error(conn, :service_unavailable, "Authorization unavailable")

  defp error(conn, status, template) do
    conn
    |> put_status(status)
    |> put_view(json: GoodBaseWeb.ErrorView.for_format(:json))
    |> render(template)
    |> halt()
  end

  defp json_error(conn, status, detail) do
    conn
    |> put_status(status)
    |> json(%{errors: %{detail: detail}})
    |> halt()
  end
end

defmodule GoodBaseWeb.ApiAccess.BufferedAdapter do
  @moduledoc false
  @behaviour Plug.Conn.Adapter

  def wrap(%Plug.Conn{adapter: {adapter, payload}} = conn) do
    %{conn | adapter: {__MODULE__, {adapter, payload, nil}}}
  end

  def flush(%Plug.Conn{adapter: {__MODULE__, {adapter, payload, nil}}} = conn) do
    %{conn | adapter: {adapter, payload}}
  end

  def flush(
        %Plug.Conn{adapter: {__MODULE__, {adapter, payload, {:resp, status, headers, body}}}} =
          conn
      ) do
    {:ok, sent_body, payload} = adapter.send_resp(payload, status, headers, body)
    %{conn | adapter: {adapter, payload}, resp_body: sent_body}
  end

  def flush(
        %Plug.Conn{
          adapter:
            {__MODULE__, {adapter, payload, {:file, status, headers, file, offset, length}}}
        } = conn
      ) do
    {:ok, sent_body, payload} = adapter.send_file(payload, status, headers, file, offset, length)
    %{conn | adapter: {adapter, payload}, resp_body: sent_body}
  end

  def flush(
        %Plug.Conn{
          adapter: {__MODULE__, {adapter, payload, {:chunked, status, headers, chunks}}}
        } = conn
      ) do
    {:ok, sent_body, payload} = adapter.send_chunked(payload, status, headers)

    {sent_body, payload} =
      chunks
      |> Enum.reverse()
      |> Enum.reduce({sent_body, payload}, fn chunk, {acc_body, acc_payload} ->
        case adapter.chunk(acc_payload, chunk) do
          :ok -> {acc_body, acc_payload}
          {:ok, body, next_payload} -> {body, next_payload}
        end
      end)

    %{conn | adapter: {adapter, payload}, resp_body: sent_body}
  end

  def flush(conn), do: conn

  @impl true
  def send_resp({adapter, payload, nil}, status, headers, body) do
    {:ok, IO.iodata_to_binary(body), {adapter, payload, {:resp, status, headers, body}}}
  end

  @impl true
  def send_file({adapter, payload, nil}, status, headers, file, offset, length) do
    {:ok, nil, {adapter, payload, {:file, status, headers, file, offset, length}}}
  end

  @impl true
  def send_chunked({adapter, payload, nil}, status, headers) do
    {:ok, "", {adapter, payload, {:chunked, status, headers, []}}}
  end

  @impl true
  def chunk({adapter, payload, {:chunked, status, headers, chunks}}, body) do
    {:ok, nil, {adapter, payload, {:chunked, status, headers, [body | chunks]}}}
  end

  @impl true
  def read_req_body({adapter, payload, deferred}, opts) do
    case adapter.read_req_body(payload, opts) do
      {:ok, data, next_payload} -> {:ok, data, {adapter, next_payload, deferred}}
      {:more, data, next_payload} -> {:more, data, {adapter, next_payload, deferred}}
      {:error, _} = error -> error
    end
  end

  @impl true
  def inform({adapter, payload, deferred}, status, headers) do
    case adapter.inform(payload, status, headers) do
      :ok -> :ok
      {:ok, next_payload} -> {:ok, {adapter, next_payload, deferred}}
      {:error, _} = error -> error
    end
  end

  @impl true
  def upgrade({adapter, payload, deferred}, protocol, opts) do
    case adapter.upgrade(payload, protocol, opts) do
      {:ok, next_payload} -> {:ok, {adapter, next_payload, deferred}}
      {:error, _} = error -> error
    end
  end

  @impl true
  def get_peer_data({adapter, payload, _}), do: adapter.get_peer_data(payload)

  @impl true
  def get_http_protocol({adapter, payload, _}), do: adapter.get_http_protocol(payload)
end
