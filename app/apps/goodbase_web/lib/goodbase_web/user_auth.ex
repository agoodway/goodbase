defmodule GoodBaseWeb.UserAuth do
  @moduledoc """
  Session handling, router plugs and LiveView `on_mount` hooks for user authentication.
  """
  use GoodBaseWeb, :verified_routes

  import Plug.Conn
  import Phoenix.Controller

  alias GoodBase.AccountContext
  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBase.Authorization
  alias GoodBaseWeb.Impersonating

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

  @unavailable_while_impersonating "Unavailable while impersonating."

  @doc "The message for an action refused while the session impersonates."
  @spec unavailable_while_impersonating() :: String.t()
  def unavailable_while_impersonating, do: @unavailable_while_impersonating

  @doc """
  Logs the user in.

  Redirects to the session's `:user_return_to` path
  or falls back to the `signed_in_path/1`.

  Emits the telemetry event `[:goodbase_web, :user_auth, :logged_in]` with
  `%{conn: conn, user: user}` as metadata, so another app can react to a
  log-in, with the request's cookies, without upstream naming it.
  """
  def log_in_user(conn, user, params \\ %{}) do
    user_return_to = get_session(conn, :user_return_to)
    :ok = GoodBase.Audit.log(Scope.for_user(user), "user.logged_in", {"user", user.id})
    :telemetry.execute([:goodbase_web, :user_auth, :logged_in], %{}, %{conn: conn, user: user})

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

    if token_id = Accounts.session_token_id(user_token) do
      :ok = Impersonation.end_for_tokens([token_id], :logged_out)
    end

    user_token && Accounts.delete_user_session_token(user_token)

    if live_socket_id = get_session(conn, :live_socket_id) do
      GoodBaseWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> renew_session(nil)
    |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
    |> redirect(to: GoodBaseWeb.AuthRedirects.path(conn, :signed_out))
  end

  @doc """
  Authenticates the user by looking into the session and remember me token.

  Will reissue the session token if it is older than the configured age.

  Then finds the session's open impersonation by its token and assigns it as
  `:impersonation`. An `:installation` impersonation makes the scope act as
  its target here, for every route; an `:account` one is applied by
  `GoodBaseWeb.Plugs.LoadAccount` inside its account. One that ended on this
  check leaves the real user's scope and a flash.
  """
  def fetch_current_scope_for_user(conn, _opts) do
    with {token, conn} <- ensure_user_token(conn),
         {user, token_inserted_at} <- Accounts.get_user_by_session_token(token) do
      conn
      |> assign(:current_scope, Scope.for_user(user))
      |> maybe_reissue_user_session_token(user, token_inserted_at)
      |> apply_impersonation()
    else
      nil -> assign(conn, :current_scope, Scope.for_user(nil))
    end
  end

  defp apply_impersonation(conn) do
    row = Impersonation.open_for_session(get_session(conn, :user_token))
    conn = assign(conn, :impersonation, row)

    case Impersonating.apply_installation(conn.assigns.current_scope, row) do
      {:ok, scope} -> assign(conn, :current_scope, scope)
      {:ended, reason} -> put_ended_flash(conn, reason)
      :not_applied -> conn
    end
  end

  @doc false
  def put_ended_flash(conn, reason) do
    case Impersonating.ended_message(reason) do
      nil -> conn
      message -> put_flash(conn, :error, message)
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
    old_token_id = Accounts.session_token_id(get_session(conn, :user_token))
    token = Accounts.generate_user_session_token(user)
    remember_me = get_session(conn, :user_remember_me)
    carry_impersonation(old_token_id, user, Accounts.session_token_id(token))

    conn
    |> renew_session(user)
    |> put_token_in_session(token)
    |> maybe_write_remember_me_cookie(token, params, remember_me)
  end

  # The session's impersonation follows its new token when the same user
  # logs in again or the token is reissued, keeping its expiry, and ends when
  # another user logs in.
  defp carry_impersonation(nil, _user, _new_token_id), do: :ok

  defp carry_impersonation(old_token_id, user, new_token_id) do
    case Impersonation.open_for_token(old_token_id) do
      nil ->
        :ok

      %{impersonator_user_id: id} when id == user.id ->
        Impersonation.rebind(old_token_id, new_token_id)

      _other_user ->
        Impersonation.end_for_tokens([old_token_id], :logged_out)
    end
  end

  # Do not renew session if the user is already logged in
  # to prevent CSRF errors or data being lost in tabs that are still open.
  # While impersonating, the logged-in user is the impersonator.
  defp renew_session(
         %{assigns: %{current_scope: %Scope{impersonator: %{user: %{id: id}}}}} = conn,
         %{id: id}
       ),
       do: conn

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

    * `:refuse_while_impersonating` - Redirects to `/dashboard` with a flash
      error while the session impersonates. For pages where something made
      would outlive the impersonation: credentials and OAuth grants.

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
      {:cont, attach_impersonation_guard(socket)}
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
    slug = params["account_slug"]

    with {:ok, account} <-
           AccountContext.get_account_for_user_by_slug(Impersonating.base_scope(scope).user, slug),
         # Subscribe before loading, so a change committed in between is not missed.
         :ok <- subscribe_to_permissions(socket, account),
         {:ok, scope, ended} <-
           Impersonating.load_account(scope, socket.assigns[:impersonation], account) do
      socket =
        socket
        |> Phoenix.Component.assign(:current_scope, scope)
        |> Phoenix.Component.assign(:current_account, account)
        |> put_ended_flash_live(ended)

      {:cont,
       socket
       |> attach_impersonation_guard()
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

  def on_mount(:refuse_while_impersonating, _params, _session, socket) do
    if Scope.impersonating?(socket.assigns[:current_scope]) do
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, @unavailable_while_impersonating)
        |> Phoenix.LiveView.redirect(to: ~p"/dashboard")

      {:halt, socket}
    else
      {:cont, socket}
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

  # An impersonating page re-checks its impersonation before it handles any
  # event or message, so a stop, expiry or lost right elsewhere stops it
  # acting as the target at once: it reloads over HTTP as the real user. A
  # timer makes an idle page leave at expiry. Other pages pay nothing.
  defp attach_impersonation_guard(socket) do
    scope = socket.assigns.current_scope

    if Phoenix.LiveView.connected?(socket) and Scope.impersonating?(scope) and
         !socket.private[:impersonation_guard] do
      ms = DateTime.diff(scope.impersonator.expires_at, DateTime.utc_now(), :millisecond)
      Process.send_after(self(), :impersonation_expired, max(ms, 0) + 50)

      socket
      |> Phoenix.LiveView.put_private(:impersonation_guard, true)
      |> Phoenix.LiveView.attach_hook(:impersonation_guard, :handle_event, &guard_event/3)
      |> Phoenix.LiveView.attach_hook(:impersonation_guard, :handle_info, &guard_info/2)
    else
      socket
    end
  end

  defp guard_event(_event, _params, socket), do: guard_impersonation(socket)

  defp guard_info(:impersonation_expired, socket) do
    with {:cont, socket} <- guard_impersonation(socket), do: {:halt, socket}
  end

  defp guard_info(_message, socket), do: guard_impersonation(socket)

  defp guard_impersonation(socket) do
    %{impersonator: impersonator} = scope = socket.assigns.current_scope

    with %Impersonation{} = row <- Impersonation.get(impersonator.impersonation_id),
         {:ok, _impersonator, _target} <- Impersonation.check(row, impersonator.user) do
      {:cont, socket}
    else
      result ->
        reason = with {:error, reason} <- result, do: reason
        to = leave_path(scope, socket.assigns[:current_account])
        {:halt, socket |> put_ended_flash_live(reason) |> Phoenix.LiveView.redirect(to: to)}
    end
  end

  defp leave_path(%{impersonator: %{kind: :account}}, %{slug: slug}),
    do: ~p"/dashboard/accounts/#{slug}"

  defp leave_path(_scope, _account), do: ~p"/dashboard"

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
    scope = socket.assigns.current_scope
    row = scope.impersonator && Impersonation.get(scope.impersonator.impersonation_id)

    case Impersonating.load_account(scope, row, account) do
      # The role change ended this page's impersonation: reload over HTTP as the real user.
      {:ok, _scope, ended} when not is_nil(ended) ->
        socket =
          socket
          |> put_ended_flash_live(ended)
          |> Phoenix.LiveView.redirect(to: ~p"/dashboard/accounts/#{account.slug}")

        {:halt, socket}

      {:error, :unauthorized} ->
        socket =
          socket
          |> Phoenix.LiveView.put_flash(:error, "Unable to access this account.")
          |> Phoenix.LiveView.redirect(to: ~p"/dashboard")

        {:halt, socket}

      {:ok, scope, nil} ->
        apply_permissions_scope(socket, scope)
    end
  end

  defp handle_permissions_info(_message, socket), do: {:cont, socket}

  defp apply_permissions_scope(socket, scope) do
    required = socket.private[:required_permission]
    plugin_access = socket.private[:plugin_access]

    cond do
      required && not MapSet.member?(scope.permissions, required) ->
        {:halt, redirect_unauthorized(socket)}

      plugin_access && not GoodBaseWeb.PluginMount.revalidate(socket, scope) ->
        {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/dashboard")}

      true ->
        socket = Phoenix.Component.assign(socket, :current_scope, scope)
        {:halt, notify_permissions_changed(socket)}
    end
  end

  defp put_ended_flash_live(socket, reason) do
    case Impersonating.ended_message(reason) do
      nil -> socket
      message -> Phoenix.LiveView.put_flash(socket, :error, message)
    end
  end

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

  # Like `fetch_current_scope_for_user/2`: the session's impersonation, and an
  # `:installation` one applied to the scope. A dead render reuses the conn's.
  defp mount_current_scope(socket, session) do
    socket
    |> Phoenix.Component.assign_new(:impersonation, fn ->
      Impersonation.open_for_session(session["user_token"])
    end)
    |> Phoenix.Component.assign_new(:current_scope, fn %{impersonation: row} ->
      {user, _} =
        if user_token = session["user_token"] do
          Accounts.get_user_by_session_token(user_token)
        end || {nil, nil}

      scope = Scope.for_user(user)

      case Impersonating.apply_installation(scope, row) do
        {:ok, impersonating} -> impersonating
        _ended_or_not_applied -> scope
      end
    end)
  end

  @doc "Returns the path to redirect to after log in."
  def signed_in_path(%Plug.Conn{} = conn), do: GoodBaseWeb.AuthRedirects.path(conn, :signed_in)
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

  @doc """
  Plug for credential and OAuth routes: refuses them while the session
  impersonates, so nothing made there outlives the impersonation as the
  target. Run it after `require_authenticated_user/2`.
  """
  def refuse_while_impersonating(conn, _opts) do
    if Scope.impersonating?(conn.assigns[:current_scope]) do
      conn
      |> put_flash(:error, @unavailable_while_impersonating)
      |> redirect(to: ~p"/dashboard")
      |> halt()
    else
      conn
    end
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn
end
