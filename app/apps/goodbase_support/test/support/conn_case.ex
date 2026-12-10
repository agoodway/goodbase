defmodule GoodBase.SupportWeb.ConnCase do
  @moduledoc """
  Test case for `apps/goodbase_support` web and LiveView tests.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint GoodBaseWeb.Endpoint

      use GoodBaseWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
      import GoodBaseWeb.ConnCase
      import GoodBase.SupportWeb.ConnCase
    end
  end

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Enables the `goodbase_support` web hooks in `:goodbase_web` application env
  for the duration of the test and restores previous values on exit.
  """
  def enable_support_web_hooks(_context \\ %{}) do
    keys = [:extra_browser_routers, :browser_plugs, :root_body, :admin_nav, :dashboard_nav]
    restore = Enum.map(keys, &{&1, Application.fetch_env(:goodbase_web, &1)})

    ExUnit.Callbacks.on_exit(fn -> restore_env(restore) end)

    extra_routers = Application.get_env(:goodbase_web, :extra_browser_routers, [])

    Application.put_env(
      :goodbase_web,
      :extra_browser_routers,
      Keyword.put(extra_routers, :support, GoodBase.SupportWeb.Router)
    )

    Application.put_env(:goodbase_web, :browser_plugs,
      support_visitor: GoodBase.SupportWeb.VisitorCookiePlug
    )

    Application.put_env(:goodbase_web, :root_body,
      support: {GoodBase.SupportWeb.Widget, :launcher}
    )

    admin_nav = Application.get_env(:goodbase_web, :admin_nav, [])

    Application.put_env(
      :goodbase_web,
      :admin_nav,
      Keyword.put(admin_nav, :support, label: "Support", path: "/admin/support")
    )

    :ok
  end

  defp restore_env(entries) do
    Enum.each(entries, fn
      {key, {:ok, val}} -> Application.put_env(:goodbase_web, key, val)
      {key, :error} -> Application.delete_env(:goodbase_web, key)
    end)
  end
end
