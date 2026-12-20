defmodule GoodBaseWeb.PluginMount do
  @moduledoc "Admission and live authorization for public, administrative and account routes."
  alias GoodBase.{Accounts, Authorization, Plugins}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Plugins.{Access, Activation, Registration}
  alias GoodBaseWeb.{PluginNavigation, RouterRegistry}
  import Phoenix.LiveView

  @doc "Require the host pipeline and path family for every route."
  def validate!(%{kind: kind, options: %{module: router}} = row)
      when kind in [:browser_router, :admin_router, :public_router] do
    if function_exported?(router, :__routes__, 0) and router.__routes__() != [] and
         Enum.all?(Registration.prefixes(row), &prefix?(kind, &1)) and
         Enum.all?(router.__routes__(), &pipeline?(router, kind, &1)), do: :ok, else: :error
  end

  def validate!(%{kind: kind}) when kind in [:admin_navigation, :user_menu], do: :ok

  def validate!(%{kind: :navigation} = row),
    do: if(PluginNavigation.valid?(row), do: :ok, else: :error)

  def validate!(%{kind: :post_session_plug, options: %{module: mod}}) do
    if function_exported?(mod, :init, 1) and function_exported?(mod, :call, 2),
      do: :ok,
      else: :error
  end

  def validate!(_), do: :error

  defp prefix?(:browser_router, path),
    do: String.starts_with?(path, "/dashboard/accounts/:account_slug/")

  defp prefix?(:admin_router, path), do: String.starts_with?(path, "/admin/")

  defp prefix?(:public_router, path),
    do: List.first(String.split(path, "/", trim: true)) not in ["admin", "dashboard", "api"]

  defp pipeline?(router, kind, route) do
    method = String.upcase(to_string(route.verb))

    required =
      case kind do
        :browser_router ->
          [:browser, :require_authenticated_user, :load_account, :without_root_menu]

        :admin_router ->
          [:browser, :require_authenticated_user, :require_superadmin, :without_root_menu]

        :public_router ->
          [:browser]
      end

    case Phoenix.Router.route_info(router, method, route.path, "localhost") do
      %{pipe_through: pipes} ->
        Enum.filter(pipes, &(&1 in required)) == required and mount_hook?(route, kind)

      _ ->
        false
    end
  end

  defp mount_hook?(%{metadata: %{phoenix_live_view: {_, _, _, session}}}, kind) do
    arg = if kind == :browser_router, do: :default, else: kind
    Enum.any?(session.extra[:on_mount] || [], &(&1.id == {__MODULE__, arg}))
  end

  defp mount_hook?(_, _), do: true

  @doc "Require an explicit page policy or one permission shared by navigation entries."
  def validate_catalog!(catalog) do
    RouterRegistry.validate_catalog!(catalog)
    GoodBaseWeb.PluginAdmin.validate_catalog!(catalog)
    routers = Registration.list(catalog, :browser_router)
    all = routers ++ Registration.list(catalog, :api_router)

    for plug <- Registration.list(catalog, :post_session_plug) do
      unless Enum.any?(all, &owns?(&1, plug)),
        do: raise(ArgumentError, "#{plug.plugin_id}.post_session_plug.prefix")
    end

    nav = Registration.list(catalog, :navigation)

    for item <- nav do
      router =
        Enum.find(routers, &destination?(&1, item)) ||
          raise(ArgumentError, "#{item.plugin_id}.navigation.path")

      validate_link!(router, item)
    end

    for row <- routers,
        not function_exported?(row.options.module, :plugin_permission, 1),
        is_nil(permission!(row, nav)),
        route <- row.options.module.__routes__() do
      unless member_view?(row, nav, live_view(route)),
        do: raise(ArgumentError, "#{row.plugin_id}.browser_router.policy")
    end

    :ok
  end

  defp validate_link!(router, %{options: %{permission: nil}} = item) do
    route =
      Enum.find(
        router.options.module.__routes__(),
        &(&1.verb == :get and &1.path == item.options.path)
      )

    unless member_view?(router, [item], live_view(route)),
      do: raise(ArgumentError, "#{item.plugin_id}.navigation.policy")
  end

  defp validate_link!(_, _), do: :ok

  defp destination?(row, item) do
    same?(row, item) and
      Enum.any?(
        row.options.module.__routes__(),
        &(&1.verb == :get and &1.path == item.options.path)
      )
  end

  @doc "Select negotiation plugs before authentication only for a matched package route."
  def post_session_plugs(conn) do
    catalog = GoodBase.Plugins.current()

    for plug <- Registration.list(catalog, :post_session_plug),
        kind =
          if(String.starts_with?(plug.options.prefix, "/api/"),
            do: :api_router,
            else: :browser_router
          ),
        router = RouterRegistry.lookup(catalog, kind, conn),
        owns?(router, plug),
        under_prefix?(
          RouterRegistry.route_info(router.options.module, conn).route,
          plug.options.prefix
        ),
        do: {plug.options.module, []}
  end

  defp under_prefix?(path, prefix), do: path == prefix or String.starts_with?(path, prefix <> "/")

  defp owns?(router, plug),
    do: same?(router, plug) and plug.options.prefix in Registration.prefixes(router)

  defp same?(row, item), do: row.plugin_id == item.plugin_id and row.capability == item.capability

  defp permission!(row, nav) do
    case for(item <- nav, destination?(row, item), uniq: true, do: item.options.permission) do
      [permission] -> permission
      _ -> raise ArgumentError, "#{row.plugin_id}.browser_router.permission"
    end
  end

  defp live_view(route) do
    case route.metadata[:phoenix_live_view] do
      {view, action, _, _} -> {view, action}
      _ -> nil
    end
  end

  defp member_view?(row, nav, view) do
    not is_nil(view) and
      Enum.any?(nav, fn item ->
        destination?(row, item) and item.options.permission == nil and
          item.policy_actions[view] == :membership
      end)
  end

  defp access(router, view, scope) do
    case Enum.find(RouterRegistry.registrations(:browser_router), &(&1.options.module == router)) do
      nil -> infrastructure(router, :public_router, scope)
      row -> page_access(row, view, scope)
    end
  end

  defp page_access(row, {view, _} = target, scope) do
    router = row.options.module
    nav = RouterRegistry.registrations(:navigation)

    permission =
      if function_exported?(router, :plugin_permission, 1),
        do: router.plugin_permission(view),
        else: permission!(row, nav)

    if is_nil(permission) and member_view?(row, nav, target),
      do: membership(scope, row),
      else: Access.authorize(scope, row, permission)
  end

  @doc "Re-resolve an explicitly approved installation member and pin the account projection."
  def membership(scope, row) do
    with {:membership, id} <- Scope.principal(scope),
         false <- Scope.impersonating?(scope),
         %{activation: :installation, registrations: rows} <-
           Plugins.catalog().by_id[row.plugin_id],
         true <- row in rows,
         {:ok, %{account_user: %{id: ^id}}} <- Authorization.load_scope(scope, scope.account),
         {:ok, pin} <- Activation.pin(scope.account.id, row.plugin_id, row.capability) do
      {:ok, {:member, scope, row, pin}}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp host(router, kind) do
    browser = GoodBaseWeb.BrowserRouter.routers() ++ GoodBaseWeb.BrowserRouter.extra_routers()
    public = RouterRegistry.routers(:public_browser_router, :extra_public_browser_routers)

    if router == GoodBaseWeb.Router or router in browser or
         (kind == :public_router and router in public), do: :host, else: {:error, :unavailable}
  end

  defp infrastructure(router, kind, scope) do
    with %{} = row <-
           Enum.find(RouterRegistry.registrations(kind), &(&1.options.module == router)),
         true <- kind == :public_router or superadmin?(scope),
         generation when is_binary(generation) <- RouterRegistry.installation(row) || false do
      {:ok, {:installation, row, generation}}
    else
      nil -> host(router, kind)
      false -> {:error, :unavailable}
    end
  end

  @doc "Recheck superadmin authority against the current user record."
  def superadmin?(scope),
    do: Scope.superadmin?(scope) and match?(%{superadmin: true}, Accounts.get_user(scope.user.id))

  @behaviour Plug
  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _) do
    view =
      case conn.private[:phoenix_live_view] do
        {module, opts, _} -> {module, opts[:action]}
        _ -> {nil, nil}
      end

    case access(Phoenix.Controller.router_module(conn), view, conn.assigns.current_scope) do
      {:error, _} -> conn |> Phoenix.Controller.redirect(to: "/dashboard") |> Plug.Conn.halt()
      _ -> conn
    end
  end

  @doc "Authorize both mounts and pin subsequent callbacks to the same activation."
  def on_mount(kind, _, _, socket) do
    scope = socket.assigns[:current_scope]

    result =
      if kind == :default,
        do: access(socket.router, {socket.view, socket.assigns[:live_action]}, scope),
        else: infrastructure(socket.router, kind, scope)

    # Host dashboard pages also need binding changes to reload navigation and access.
    if connected?(socket) and (kind == :default or match?({:ok, _}, result)) do
      Phoenix.PubSub.subscribe(GoodBase.PubSub, "goodbase:plugins")
    end

    case result do
      :host ->
        {:cont, socket}

      {:error, _} ->
        deny(socket)

      {:ok, ref} ->
        socket =
          socket
          |> put_private(:plugin_access, ref)
          |> attach_hook(__MODULE__, :handle_event, fn _, _, s -> check(ref, s) end)
          |> attach_hook(__MODULE__, :handle_params, fn _, _, s -> check(ref, s) end)
          |> attach_hook(__MODULE__, :handle_async, fn _, _, s -> check(ref, s) end)
          |> attach_hook(__MODULE__, :handle_info, fn message, s ->
            check_message(ref, message, s)
          end)

        {:cont, socket}
    end
  end

  @doc """
  Revalidates a mounted LiveView socket's pinned plugin access against `scope`.

  Handles `{:installation, row, generation}`, `{:member, old_scope, row, pin}`,
  and 5-tuple `GoodBase.Plugins.Access` references so unrelated permission
  updates preserve valid sessions while membership removal, superadmin
  revocation, or installation disablement/replacement terminate them.
  """
  @spec revalidate(Phoenix.LiveView.Socket.t(), GoodBase.Accounts.Scope.t() | nil) :: boolean()
  def revalidate(socket, scope) do
    revalidate_ref(socket.private[:plugin_access], socket, scope)
  end

  defp revalidate_ref(nil, _socket, _scope), do: true

  defp revalidate_ref({:installation, row, generation}, socket, scope) do
    infrastructure(socket.router, row.kind, scope) == {:ok, {:installation, row, generation}}
  end

  defp revalidate_ref({:member, _old_scope, row, pin}, socket, scope) do
    match?(
      {:ok, {:member, _refreshed, ^row, ^pin}},
      page_access(row, {socket.view, socket.assigns[:live_action]}, scope)
    )
  end

  defp revalidate_ref(ref, _socket, scope), do: Access.current?(ref, scope)

  defp check_message({:installation, _, _} = ref, _, socket), do: check(ref, socket)
  defp check_message({:member, _, _, _} = ref, _, socket), do: check(ref, socket)

  defp check_message(ref, {:binding_changed, account, plugin, _}, socket) do
    if Access.matches?(ref, account, plugin), do: check(ref, socket), else: {:cont, socket}
  end

  defp check_message(ref, _, socket), do: check(ref, socket)

  defp check(_ref, socket) do
    if revalidate(socket, socket.assigns[:current_scope]),
      do: {:cont, socket},
      else: deny(socket)
  end

  defp deny(socket), do: {:halt, redirect(socket, to: "/dashboard")}
end
