defmodule GoodBase.AnalyticsWeb.AccountPageViews do
  @moduledoc """
  Records each account page a member views in the account's workspace, an
  `on_mount` hook for every account page (`config :goodbase_web,
  :account_on_mount`).

  It runs on each `handle_params` of the connected LiveView, so it records the
  first view once (not the static render too) and every LiveView navigation
  after it. The user agent and client IP come from the socket's connect info,
  as `GoodBaseWeb.AuditRequestInfo` reads them.
  """

  import Phoenix.LiveView

  alias GoodBaseWeb.ClientIP

  @doc false
  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) do
      device = device(socket)

      {:cont,
       attach_hook(socket, __MODULE__, :handle_params, fn _params, uri, socket ->
         GoodBase.Analytics.track_account_page_view(
           socket.assigns.current_scope,
           Map.put(device, :url, uri)
         )

         {:cont, socket}
       end)}
    else
      {:cont, socket}
    end
  end

  defp device(socket) do
    ip =
      case get_connect_info(socket, :peer_data) do
        %{address: address} ->
          headers = get_connect_info(socket, :x_headers) || []

          %Plug.Conn{remote_ip: address, req_headers: headers}
          |> ClientIP.resolve()
          |> ClientIP.to_string()

        _none ->
          nil
      end

    %{user_agent: get_connect_info(socket, :user_agent), ip_address: ip}
  end
end
