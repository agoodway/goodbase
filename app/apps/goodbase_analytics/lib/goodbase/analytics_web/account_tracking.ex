defmodule GoodBase.AnalyticsWeb.AccountTracking do
  @moduledoc """
  Tracks what members do on account pages, an `on_mount` hook for every
  account page (`config :goodbase_web, :account_on_mount`).

  Page views: on each `handle_params` of the connected LiveView it records
  the view in the account's workspace, so the first view counts once (not the
  static render too), and so does every LiveView navigation after it. The
  browser client records the app workspace's copy.

  Custom events: it handles the `analytics:track` event, so a template
  records one without any code in its LiveView:

      <.button phx-click={JS.push("analytics:track", value: %{name: "report_exported", format: "csv"})}>

  `name` is the event's name and the other values its properties, checked
  by `GoodBase.Analytics.browser_event/2`. The event goes to the app
  workspace and the account's, with the page's URL.

  The user agent and client IP come from the socket's connect info, as
  `GoodBaseWeb.AuditRequestInfo` reads them.
  """

  import Phoenix.LiveView

  alias GoodBase.Analytics
  alias GoodBaseWeb.ClientIP

  @doc false
  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) do
      device = device(socket)

      {:cont,
       socket
       |> attach_hook(__MODULE__, :handle_params, fn _params, uri, socket ->
         Analytics.track_account_copy(
           socket.assigns.current_scope,
           "pageview",
           Map.put(device, :url, uri)
         )

         {:cont, put_private(socket, __MODULE__, uri)}
       end)
       |> attach_hook(__MODULE__, :handle_event, &handle_event/3)}
    else
      {:cont, socket}
    end
  end

  defp handle_event("analytics:track", params, socket) do
    {name, properties} = Map.pop(params, "name")

    with {:ok, name, properties} <- Analytics.browser_event(name, properties) do
      Analytics.track(socket.assigns.current_scope, name, properties,
        url: socket.private[__MODULE__]
      )
    end

    {:halt, socket}
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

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
