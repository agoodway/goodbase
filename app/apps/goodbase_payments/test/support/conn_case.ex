defmodule GoodBase.PaymentsWeb.ConnCase do
  @moduledoc """
  Test case for `apps/goodbase_payments` controller, LiveView, and admin section tests.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint GoodBaseWeb.Endpoint

      use GoodBaseWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import GoodBaseWeb.ConnCase
      import GoodBase.PaymentsWeb.ConnCase
    end
  end

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Enables the `goodbase_payments` web router and admin account section hooks in
  `:goodbase_web` application env for the duration of the test.
  """
  def enable_payments_web_hooks(_context \\ %{}) do
    keys = [:extra_browser_routers, :admin_account_sections, :user_menu]
    restore = Enum.map(keys, &{&1, Application.fetch_env(:goodbase_web, &1)})
    ExUnit.Callbacks.on_exit(fn -> restore_env(restore) end)

    extra_routers = Application.get_env(:goodbase_web, :extra_browser_routers, [])

    Application.put_env(
      :goodbase_web,
      :extra_browser_routers,
      Keyword.put(extra_routers, :payments, GoodBase.PaymentsWeb.Router)
    )

    admin_sections = Application.get_env(:goodbase_web, :admin_account_sections, [])

    Application.put_env(
      :goodbase_web,
      :admin_account_sections,
      Keyword.put(admin_sections, :billing,
        label: "Billing",
        component: GoodBase.PaymentsWeb.Admin.AccountBillingComponent
      )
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
