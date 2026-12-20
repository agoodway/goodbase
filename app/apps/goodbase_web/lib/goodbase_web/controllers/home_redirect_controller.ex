defmodule GoodBaseWeb.HomeRedirectController do
  @moduledoc "Redirects the home page to a configured local path."
  use GoodBaseWeb, :controller
  @doc false
  def index(conn, _params) do
    {:redirect, path} = Application.fetch_env!(:goodbase_web, :home_page)
    redirect(conn, to: path)
  end
end
