defmodule UserAppWeb.TopBar do
  @moduledoc """
  A user app's dashboard top bar widgets, named in
  `config :goodbase_web, :dashboard_top_bar` by the tests.
  """
  use GoodBaseWeb, :html

  @doc "A plan badge for the current account."
  def plan_badge(assigns) do
    ~H"""
    <.tag :if={@current_account} id="plan-badge">Pro · {@current_account.slug}</.tag>
    """
  end

  @doc "A widget with nothing to show."
  def nothing(assigns), do: ~H""

  @doc "A `<meta>` element for `Layouts.root_head/1` tests."
  def head_meta(assigns) do
    ~H"""
    <meta
      name="user-app-head"
      content={(@current_scope && @current_scope.user.email) || "anonymous"}
    />
    """
  end

  @doc "A root body marker for `config :goodbase_web, :root_body` tests."
  def root_body_marker(assigns) do
    ~H"""
    <div id="root-body-marker" data-path={@conn.request_path}>
      {if @current_scope && @current_scope.user, do: @current_scope.user.email, else: "anon"}
    </div>
    """
  end
end
