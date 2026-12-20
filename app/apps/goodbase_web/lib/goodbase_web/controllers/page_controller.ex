defmodule GoodBaseWeb.PageController do
  @moduledoc """
  Serves the static marketing pages.
  """
  use GoodBaseWeb, :controller

  @doc """
  Renders the home page.
  """
  def home(conn, _params) do
    render(conn, :home)
  end
end
