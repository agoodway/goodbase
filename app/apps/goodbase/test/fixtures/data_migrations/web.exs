Application.ensure_loaded(:goodbase_web)
endpoint = GoodBaseWeb.Endpoint
config = Application.fetch_env!(:goodbase_web, endpoint)
http = Keyword.put(config[:http], :ip, {127, 0, 0, 1})
Application.put_env(:goodbase_web, endpoint, Keyword.merge(config, http: http, server: true))

if System.fetch_env!("PORT") == "49122" do
  Code.require_file("plugin.exs", __DIR__)

  defmodule Rehearsal.Feature do
    alias GoodBase.Plugins.Activation
    def init(opts), do: opts

    def call(conn, _) do
      with {:ok, _} <- Activation.resolve(:installation, "demo.rotation", "read"),
           %{rows: [[1], [2], [3]] = rows} <-
             GoodBase.Repo.query!(
               "SELECT item FROM sample WHERE account_id=1 AND copies=1 ORDER BY item"
             ) do
        Plug.Conn.send_resp(conn, 200, JSON.encode!(rows))
      else
        _ -> Plug.Conn.send_resp(conn, 404, "")
      end
    end
  end

  defmodule Rehearsal.Router do
    use Phoenix.Router, helpers: false
    get("/feature", Rehearsal.Feature, [])
  end

  Application.put_env(:goodbase_web, :extra_public_browser_routers, rotation: Rehearsal.Router)
end

{:ok, _} = Application.ensure_all_started(:goodbase_web)
Process.sleep(:infinity)
