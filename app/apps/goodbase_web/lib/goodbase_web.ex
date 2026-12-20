defmodule GoodBaseWeb do
  @moduledoc """
  The entrypoint for defining your web interface, such
  as controllers, components, channels, and so on.

  This can be used in your application as:

      use GoodBaseWeb, :controller
      use GoodBaseWeb, :html

  The definitions below will be executed for every controller,
  component, etc, so keep them short and clean, focused
  on imports, uses and aliases.

  Do NOT define functions inside the quoted expressions
  below. Instead, define additional modules and import
  those modules here.
  """

  @doc """
  Top-level paths under `priv/static` that the endpoint serves and `~p` verifies.
  """
  @extra_static_paths Application.compile_env(:goodbase_web, :extra_static_paths, [])
  def static_paths,
    do: Enum.uniq(~w(assets fonts images favicon.ico robots.txt) ++ @extra_static_paths)

  @doc """
  Quoted setup for `use GoodBaseWeb, :router`.
  """
  def router do
    quote do
      use Phoenix.Router, helpers: false

      # Import common connection and controller functions to use in pipelines
      import Plug.Conn
      import Phoenix.Controller
      import Phoenix.LiveView.Router
    end
  end

  @doc """
  Quoted setup for `use GoodBaseWeb, :channel`.
  """
  def channel do
    quote do
      use Phoenix.Channel
    end
  end

  @doc """
  Quoted setup for `use GoodBaseWeb, :controller`.
  """
  def controller do
    quote do
      use Phoenix.Controller, formats: [:html, :json]

      use Gettext, backend: GoodBaseWeb.Gettext

      import Plug.Conn

      unquote(verified_routes())
    end
  end

  @doc """
  Quoted setup for `use GoodBaseWeb, :live_view`.
  """
  def live_view do
    quote do
      use Phoenix.LiveView

      on_mount GoodBaseWeb.CorrelationHook
      on_mount GoodBaseWeb.AuditRequestInfo

      unquote(html_helpers())
    end
  end

  @doc """
  Quoted setup for `use GoodBaseWeb, :live_component`.
  """
  def live_component do
    quote do
      use Phoenix.LiveComponent

      unquote(html_helpers())
    end
  end

  @doc """
  Quoted setup for `use GoodBaseWeb, :html`.
  """
  def html do
    quote do
      use Phoenix.Component

      # Import convenience functions from controllers
      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      # Include general helpers for rendering HTML
      unquote(html_helpers())
    end
  end

  defp html_helpers do
    quote do
      # Translation
      use Gettext, backend: GoodBaseWeb.Gettext

      # HTML escaping functionality
      import Phoenix.HTML
      # UI components, one module per pattern (see DESIGN.md)
      import GoodBaseWeb.CoreComponents
      import GoodBaseWeb.Components.Actions
      import GoodBaseWeb.Components.Charts
      import GoodBaseWeb.Components.Conversation
      import GoodBaseWeb.Components.Data
      import GoodBaseWeb.Components.Dialogs
      import GoodBaseWeb.Components.Forms
      import GoodBaseWeb.Components.Page
      import GoodBaseWeb.Components.Status
      import GoodBaseWeb.Components.Templates
      import GoodBaseWeb.Components.Views

      # Common modules used in templates
      alias GoodBaseWeb.Layouts
      alias Phoenix.LiveView.JS

      # Routes generation with the ~p sigil
      unquote(verified_routes())
    end
  end

  @doc """
  Quoted setup for the `~p` sigil, checked against the upstream endpoint and router.
  """
  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: GoodBaseWeb.Endpoint,
        router: GoodBaseWeb.Router,
        statics: GoodBaseWeb.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
