defmodule GoodBaseWeb.Admin.TemplatesRedirectController do
  @moduledoc """
  Redirects legacy `/admin/email-templates*` bookmarks to `/admin/templates*`.
  """
  use GoodBaseWeb, :controller

  @doc "Redirects `/admin/email-templates` to `/admin/templates?kind=email`."
  def index(conn, _params) do
    redirect(conn, to: ~p"/admin/templates?kind=email")
  end

  @doc "Redirects `/admin/email-templates/layout` to `/admin/templates/layout`."
  def layout(conn, _params) do
    redirect(conn, to: ~p"/admin/templates/layout")
  end

  @doc "Redirects `/admin/email-templates/:key` to `/admin/templates/:key`."
  def edit(conn, %{"key" => key}) do
    redirect(conn, to: ~p"/admin/templates/#{key}")
  end
end
