defmodule GoodBaseWeb.AuditRequestInfo do
  @moduledoc """
  Gives `GoodBase.Audit.log/4` the client IP and user agent of the request or
  LiveView that is running, through `GoodBase.Audit.put_request_info/1`.

  As a plug (in `GoodBaseWeb.Endpoint`) it covers every HTTP request: pages,
  the API and MCP. As an `on_mount` hook (installed by
  `use GoodBaseWeb, :live_view`) it covers a connected LiveView, which runs in
  its own process. A user app's own web module adds
  `on_mount GoodBaseWeb.AuditRequestInfo` to get the same behaviour.

  The IP is resolved by `GoodBaseWeb.ClientIP`. A LiveView sees only the
  socket's peer and its `x-` headers, so behind a proxy that sends only
  `fly-client-ip` or `cf-connecting-ip` its entries carry the proxy's address.
  """

  @behaviour Plug

  alias GoodBase.Audit
  alias GoodBaseWeb.ClientIP

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    put(conn, conn |> Plug.Conn.get_req_header("user-agent") |> List.first())
    conn
  end

  @doc "Sets the request info of a connected LiveView from its connect info."
  def on_mount(:default, _params, _session, socket) do
    if Phoenix.LiveView.connected?(socket) do
      case Phoenix.LiveView.get_connect_info(socket, :peer_data) do
        %{address: address} ->
          headers = Phoenix.LiveView.get_connect_info(socket, :x_headers) || []
          conn = %Plug.Conn{remote_ip: address, req_headers: headers}
          put(conn, Phoenix.LiveView.get_connect_info(socket, :user_agent))

        _none ->
          :ok
      end
    end

    {:cont, socket}
  end

  defp put(conn, user_agent) do
    Audit.put_request_info(
      source_ip: conn |> ClientIP.resolve() |> ClientIP.to_string(),
      user_agent: user_agent
    )
  end
end
