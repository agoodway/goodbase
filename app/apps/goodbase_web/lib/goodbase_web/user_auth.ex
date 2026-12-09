defmodule GoodBaseWeb.UserAuth do
  @moduledoc """
  Session handling, router plugs and LiveView `on_mount` hooks for user authentication.
  """
  use GoodBaseWeb, :verified_routes

  import Plug.Conn
  import Phoenix.Controller

  alias GoodBase.AccountContext
  alias GoodBase.Accounts
  alias GoodBase.Accounts.Scope
  alias GoodBase.Authorization

  # Make the remember me cookie valid for 14 days. This should match
  # the session validity setting in UserToken.
  @max_cookie_age_in_days 14
  @remember_me_cookie "_good_base_web_user_remember_me"
  @remember_me_options [
    sign: true,
    max_age: @max_cookie_age_in_days * 24 * 60 * 60,
    same_site: "Lax"
  ]

  # How old the session token should be before a new one is issued. When a request is made
  # with a session token older than this value, then a new session token will be created
  # and the session and remember-me cookies (if set) will be updated with the new token.
  # Lowering this value will result in more tokens being created by active users. Increasing
  # it will result in less time before a session token expires for a user to get issued a new
  # token. This can be set to a value greater than `@max_cookie_age_in_days` to disable
  # the reissuing of tokens completely.
  @session_reissue_age_in_days 7

  @doc """
  Logs the user in.

  Redirects to the session's `:user_return_to` path
  or falls back to the `signed_in_path/1`.
  """
  def log_in_user(conn, user, params \\ %{}) do
    user_return_to = get_session(conn, :user_return_to)
    :ok = GoodBase.Audit.log(Scope.for_user(user), "user.logged_in", {"user", user.id})

    conn
    |> create_or_extend_session(user, params)
    |> delete_session(:user_return_to)
    |> redirect(to: user_return_to || signed_in_path(conn))
  end

  @doc """
  Logs the user out.

  It clears all session data for safety. See renew_session.
  """
  def log_out_user(conn) do
    user_token = get_session(conn, :user_token)
    user_token && Accounts.delete_user_session_token(user_token)

    if live_socket_id = get_session(conn, :live_socket_id) do
      GoodBaseWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> renew_session(nil)
    |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
    |> redirect(to: ~p"/")
  end

  @doc """
  Authenticates the user by looking into the session and remember me token.

  Will reissue the session token if it is older than the configured age.
  """
  def fetch_current_scope_for_user(conn, _opts) do
    with {token, conn} <- ensure_user_token(conn),
         {user, token_inserted_at} <- Accounts.get_user_by_session_token(token) do
      conn
      |> assign(:current_scope, Scope.for_user(user))
      |> maybe_reissue_user_session_token(user, token_inserted_at)
    else
      nil -> assign(conn, :current_scope, Scope.for_user(nil))
    end
  end

  defp ensure_user_token(conn) do
    if token = get_session(conn, :user_token) do
      {token, conn}
    else
      conn = fetch_cookies(conn, signed: [@remember_me_cookie])

      if token = conn.cookies[@remember_me_cookie] do
        {token, conn |> put_token_in_session(token) |> put_session(:user_remember_me, true)}
      else
        nil
      end
    end
  end

  # Reissue the session token if it is older than the configured reissue age.
  defp maybe_reissue_user_session_token(conn, user, token_inserted_at) do
    token_age = NaiveDateTime.diff(NaiveDateTime.utc_now(:second), token_inserted_at, :day)

    if token_age >= @session_reissue_age_in_days do
      create_or_extend_session(conn, user, %{})
    else
      conn
    end
  end

  # This function is the one responsible for creating session tokens
  # and storing them safely in the session and cookies. It may be called
  # either when logging in, during sudo mode, or to renew a session which
  # will soon expire.
  #
  # When the session is created, rather than extended, the renew_session
  # function will clear the session to avoid fixation attacks. See the
  # renew_session function to customize this behaviour.
  defp create_or_extend_session(conn, user, params) do
    token = Accounts.generate_user_session_token(user)
    remember_me = get_session(conn, :user_remember_me)

    conn
    |> renew_session(user)
    |> put_token_in_session(token)
    |> maybe_write_remember_me_cookie(token, params, remember_me)
  end

  # Do not renew session if the user is already logged in
  # to prevent CSRF errors or data being lost in tabs that are still open
  defp renew_session(conn, user) when conn.assigns.current_scope.user.id == user.id do
    conn
  end

  # This function renews the session ID and erases the whole
  # session to avoid fixation attacks. If there is any data
  # in the session you may want to preserve after log in/log out,
  # you must explicitly fetch the session data before clearing
  # and then immediately set it after clearing, for example:
  #
  #     defp renew_session(conn, _user) do
  #       delete_csrf_token()
  #       preferred_locale = get_session(conn, :preferred_locale)
  #
  #       conn
  #       |> configure_session(renew: true)
  #       |> clear_session()
  #       |> put_session(:preferred_locale, preferred_locale)
  #     end
  #
  # `:last_account_id` survives the renewal so the dashboard reopens on the
  # account the user last visited.
  defp renew_session(conn, _user) do
    delete_csrf_token()
    last_account_id = get_session(conn, :last_account_id)

    conn =
      conn
      |> configure_session(renew: true)
      |> clear_session()

    if last_account_id do
      put_session(conn, :last_account_id, last_account_id)
    else
      conn
    end
  end

  defp maybe_write_remember_me_cookie(conn, token, %{"remember_me" => "true"}, _),
    do: write_remember_me_cookie(conn, token)

  defp maybe_write_remember_me_cookie(conn, token, _params, true),
    do: write_remember_me_cookie(conn, token)

  defp maybe_write_remember_me_cookie(conn, _token, _params, _), do: conn

  defp write_remember_me_cookie(conn, token) do
    conn
    |> put_session(:user_remember_me, true)
    |> put_resp_cookie(@remember_me_cookie, token, @remember_me_options)
  end

  defp put_token_in_session(conn, token) do
    conn
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, user_session_topic(token))
  end

  @doc """
  Disconnects existing sockets for the given tokens.
  """
  def disconnect_sessions(tokens) do
    Enum.each(tokens, fn %{token: token} ->
      GoodBaseWeb.Endpoint.broadcast(user_session_topic(token), "disconnect", %{})
    end)
  end

  defp user_session_topic(token), do: "users_sessions:#{Base.url_encode64(token)}"

  @doc """
  Handles mounting and authenticating the current_scope in LiveViews.

  ## `on_mount` arguments

    * `:mount_current_scope` - Assigns current_scope
      to socket assigns based on user_token, or nil if
      there's no user_token or no matching user.

    * `:require_authenticated` - Authenticates the user from the session,
      and assigns the current_scope to socket assigns based
      on user_token.
      Redirects to login page if there's no logged user.

    * `:load_account_context` - Assigns `current_account` from the
      `account_slug` param when the user is a member of that account, and
      replaces `current_scope` with the scope loaded for it (membership and
      permissions). Redirects to `/dashboard` otherwise. Run it after
      `:require_authenticated`. When the socket is connected it also
      subscribes to the account's permissions topic: on a role change the
      scope is reloaded, a user who lost the membership is sent to
      `/dashboard`, and a page whose required permission is gone is sent
      back to the account dashboard.

    * `{:require_permission, name}` - Redirects to the account dashboard with
      a flash error unless `current_scope` holds the permission. Run it after
      `:load_account_context`; without an account in the scope it raises
      `ArgumentError`. For example
      `on_mount {GoodBaseWeb.UserAuth, {:require_permission, "roles:view"}}`.
      When several are stacked on one LiveView, only the last is re-checked
      when the account's roles change.

    * `:require_superadmin` - Raises `GoodBaseWeb.NotFoundError` unless the
      current user is a superadmin, so the page answers 404 and its
      existence is not revealed. Run it after `:require_authenticated`.

  ## Optional LiveView callback

  A LiveView may export `permissions_changed(socket)`, which receives the
  socket after `current_scope` was reloaded because the account's roles
  changed, and returns the socket. Use it to reload data the permissions
  affect. LiveViews need no `handle_info/2` clause for the change message.

  ## Examples

  Use the `on_mount` lifecycle macro in LiveViews to mount or authenticate
  the `current_scope`:

      defmodule GoodBaseWeb.PageLive do
        use GoodBaseWeb, :live_view

        on_mount {GoodBaseWeb.UserAuth, :mount_current_scope}
        ...
      end

  Or use the `live_session` of your router to invoke the on_mount callback:

      live_session :authenticated, on_mount: [{GoodBaseWeb.UserAuth, :require_authenticated}] do
        live "/profile", ProfileLive, :index
      end
  """
  def on_mount(:mount_current_scope, _params, session, socket) do
    {:cont, mount_current_scope(socket, session)}
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if socket.assigns.current_scope && socket.assigns.current_scope.user do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, "You must log in to access this page.")
        |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

      {:halt, socket}
    end
  end

  def on_mount(:require_sudo_mode, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if Accounts.sudo_mode?(socket.assigns.current_scope.user, -10) do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, "You must re-authenticate to access this page.")
        |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

      {:halt, socket}
    end
  end

  def on_mount(:load_account_context, params, _session, socket) do
    scope = socket.assigns.current_scope

    with {:ok, account} <-
           AccountContext.get_account_for_user_by_slug(scope.user, params["account_slug"]),
         # Subscribe before loading, so a change committed in between is not missed.
         :ok <- subscribe_to_permissions(socket, account),
         {:ok, scope} <- Authorization.load_scope(scope, account) do
      socket =
        socket
        |> Phoenix.Component.assign(:current_scope, scope)
        |> Phoenix.Component.assign(:current_account, account)

      {:cont,
       socket
       |> attach_permissions_refresh()
       |> GoodBaseWeb.NotificationHook.attach(scope)}
    else
      _ ->
        socket =
          socket
          |> Phoenix.LiveView.put_flash(:error, "Unable to access this account.")
          |> Phoenix.LiveView.redirect(to: ~p"/dashboard")

        {:halt, socket}
    end
  end

  def on_mount({:require_permission, name}, _params, _session, socket) do
    unless match?(%{account: %{}}, socket.assigns[:current_scope]) do
      raise ArgumentError,
            "{:require_permission, #{inspect(name)}} needs an account: " <>
              "run it after :load_account_context"
    end

    socket = Phoenix.LiveView.put_private(socket, :required_permission, name)

    if Authorization.can?(socket.assigns.current_scope, name) do
      {:cont, socket}
    else
      {:halt, redirect_unauthorized(socket)}
    end
  end

  def on_mount(:require_superadmin, _params, _session, socket) do
    if Scope.superadmin?(socket.assigns[:current_scope]) do
      {:cont, socket}
    else
      raise GoodBaseWeb.NotFoundError
    end
  end

  defp subscribe_to_permissions(socket, account) do
    if Phoenix.LiveView.connected?(socket), do: Authorization.subscribe(account.id)
    :ok
  end

  defp attach_permissions_refresh(socket) do
    if Phoenix.LiveView.connected?(socket) do
      Phoenix.LiveView.attach_hook(
        socket,
        :permissions_refresh,
        :handle_info,
        &handle_permissions_info/2
      )
    else
      socket
    end
  end

  defp handle_permissions_info({:permissions_changed, _account_id}, socket) do
    account = socket.assigns.current_account

    case Authorization.load_scope(socket.assigns.current_scope, account) do
      {:error, :unauthorized} ->
        socket =
          socket
          |> Phoenix.LiveView.put_flash(:error, "Unable to access this account.")
          |> Phoenix.LiveView.redirect(to: ~p"/dashboard")

        {:halt, socket}

      {:ok, scope} ->
        required = socket.private[:required_permission]

        if required && not MapSet.member?(scope.permissions, required) do
          {:halt, redirect_unauthorized(socket)}
        else
          socket = Phoenix.Component.assign(socket, :current_scope, scope)
          {:halt, notify_permissions_changed(socket)}
        end
    end
  end

  defp handle_permissions_info(_message, socket), do: {:cont, socket}

  defp notify_permissions_changed(socket) do
    view = socket.view
    Code.ensure_loaded(view)

    if function_exported?(view, :permissions_changed, 1) do
      view.permissions_changed(socket)
    else
      socket
    end
  end

  defp redirect_unauthorized(socket) do
    socket
    |> Phoenix.LiveView.put_flash(:error, "You are not authorized to view this page.")
    |> Phoenix.LiveView.redirect(
      to: ~p"/dashboard/accounts/#{socket.assigns.current_account.slug}"
    )
  end

  defp mount_current_scope(socket, session) do
    Phoenix.Component.assign_new(socket, :current_scope, fn ->
      {user, _} =
        if user_token = session["user_token"] do
          Accounts.get_user_by_session_token(user_token)
        end || {nil, nil}

      Scope.for_user(user)
    end)
  end

  @doc "Returns the path to redirect to after log in."
  # the user was already logged in, redirect to settings
  def signed_in_path(%Plug.Conn{assigns: %{current_scope: %Scope{user: %Accounts.User{}}}}) do
    ~p"/users/settings"
  end

  def signed_in_path(_), do: ~p"/"

  @doc """
  Plug for routes that require the user to be authenticated.
  """
  def require_authenticated_user(conn, _opts) do
    if conn.assigns.current_scope && conn.assigns.current_scope.user do
      conn
    else
      conn
      |> put_flash(:error, "You must log in to access this page.")
      |> maybe_store_return_to()
      |> redirect(to: ~p"/users/log-in")
      |> halt()
    end
  end

  @doc """
  Plug for routes only a superadmin may see.

  Raises `GoodBaseWeb.NotFoundError` for everyone else, so the route answers
  404 and its existence is not revealed. Run it after
  `require_authenticated_user/2`, which sends signed-out users to log in.
  """
  def require_superadmin(conn, _opts) do
    if Scope.superadmin?(conn.assigns[:current_scope]) do
      conn
    else
      raise GoodBaseWeb.NotFoundError
    end
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn
end
