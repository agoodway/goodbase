defmodule GoodBaseWeb.Oauth.MetadataController do
  @moduledoc """
  RFC 9728 protected-resource metadata and RFC 8414 authorization-server metadata.
  """

  use GoodBaseWeb, :controller

  alias GoodBase.AccountContext
  alias GoodBase.MCP
  alias GoodBase.Oauth

  @doc "RFC 9728 protected-resource metadata for an active account slug."
  def protected_resource(conn, %{"account_slug" => slug}) do
    with_active_account(conn, slug, fn account ->
      json(conn, Oauth.protected_resource_metadata(account.slug))
    end)
  end

  @doc "RFC 9728 protected-resource metadata for `/api/v1`."
  def api_protected_resource(conn, _params) do
    json(conn, Oauth.api_protected_resource_metadata())
  end

  @doc "RFC 9728 protected-resource metadata for `/admin/mcp` when configured."
  def admin_protected_resource(conn, _params) do
    with_admin_mcp(conn, fn ->
      json(conn, Oauth.admin_protected_resource_metadata())
    end)
  end

  @doc "RFC 8414 authorization-server metadata: installation-wide, or an active account's."
  def authorization_server(conn, %{"account_slug" => slug}) do
    with_active_account(conn, slug, fn account ->
      json(conn, Oauth.authorization_server_metadata(account.slug))
    end)
  end

  def authorization_server(conn, _params) do
    json(conn, Oauth.authorization_server_metadata())
  end

  @doc "RFC 8414 authorization-server metadata for `/admin/mcp` when configured."
  def admin_authorization_server(conn, _params) do
    with_admin_mcp(conn, fn ->
      json(conn, Oauth.admin_authorization_server_metadata())
    end)
  end

  @doc "CORS preflight for metadata documents."
  def options(conn, _params) do
    send_resp(conn, 200, "")
  end

  defp with_active_account(conn, slug, fun) do
    case AccountContext.get_active_account_by_slug(slug) do
      {:ok, account} -> fun.(account)
      {:error, :not_found} -> not_found(conn)
    end
  end

  defp with_admin_mcp(conn, fun) do
    if MCP.admin_enabled?(), do: fun.(), else: not_found(conn)
  end

  defp not_found(conn) do
    conn
    |> put_status(:not_found)
    |> json(%{"error" => "not_found", "error_description" => "Not found"})
  end
end
