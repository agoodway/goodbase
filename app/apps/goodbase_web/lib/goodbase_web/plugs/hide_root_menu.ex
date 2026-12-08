defmodule GoodBaseWeb.Plugs.HideRootMenu do
  @moduledoc """
  Leaves the site-wide menu out of the root layout.

  Pipe routes through it when their layout has its own navigation, as the
  admin section does:

      pipeline :admin_shell do
        plug GoodBaseWeb.Plugs.HideRootMenu
      end
  """
  import Plug.Conn

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts), do: assign(conn, :root_menu, false)
end
