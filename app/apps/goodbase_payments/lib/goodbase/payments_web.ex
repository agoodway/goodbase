defmodule GoodBase.PaymentsWeb do
  @moduledoc """
  Web macros for `apps/goodbase_payments` LiveViews, controllers, and
  components, built on `GoodBaseWeb`'s shared UI pattern modules and layouts.
  """

  @doc "Quoted setup for `use GoodBase.PaymentsWeb, :live_view`."
  def live_view do
    quote do
      use Phoenix.LiveView

      on_mount GoodBaseWeb.CorrelationHook
      on_mount GoodBaseWeb.AuditRequestInfo

      unquote(html_helpers())
    end
  end

  @doc "Quoted setup for `use GoodBase.PaymentsWeb, :controller`."
  def controller do
    quote do
      use Phoenix.Controller, formats: [:html]

      import Plug.Conn

      use Phoenix.VerifiedRoutes,
        endpoint: GoodBaseWeb.Endpoint,
        router: GoodBaseWeb.Router,
        statics: GoodBaseWeb.static_paths()
    end
  end

  @doc "Quoted setup for `use GoodBase.PaymentsWeb, :live_component`."
  def live_component do
    quote do
      use Phoenix.LiveComponent

      unquote(html_helpers())
    end
  end

  @doc "Quoted setup for `use GoodBase.PaymentsWeb, :html`."
  def html do
    quote do
      use Phoenix.Component

      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      unquote(html_helpers())
    end
  end

  defp html_helpers do
    quote do
      use Gettext, backend: GoodBaseWeb.Gettext

      import Phoenix.HTML
      import GoodBaseWeb.CoreComponents
      import GoodBaseWeb.Components.Actions
      import GoodBaseWeb.Components.Data
      import GoodBaseWeb.Components.Dialogs
      import GoodBaseWeb.Components.Forms
      import GoodBaseWeb.Components.Page
      import GoodBaseWeb.Components.Status

      alias GoodBaseWeb.Layouts
      alias Phoenix.LiveView.JS

      use Phoenix.VerifiedRoutes,
        endpoint: GoodBaseWeb.Endpoint,
        router: GoodBaseWeb.Router,
        statics: GoodBaseWeb.static_paths()
    end
  end

  @doc "Dispatches to `:live_view`, `:controller`, or `:html`."
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
