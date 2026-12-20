defmodule GoodBase.Webhooks.Receiver do
  @moduledoc """
  A webhook receiver for tests: a Bandit server on a free loopback port that
  sends each request to the test process as `{:webhook, %{headers:, body:,
  host:}}` and answers with `respond.(conn)`, which returns a conn.

      %{url: url} = start_receiver(fn conn -> Plug.Conn.send_resp(conn, 200, "ok") end)
  """

  @behaviour Plug

  @doc "Starts a receiver under the test supervisor. Returns its URL and port."
  @spec start((Plug.Conn.t() -> Plug.Conn.t())) :: %{url: String.t(), port: pos_integer()}
  def start(respond) do
    spec =
      Supervisor.child_spec(
        {Bandit,
         plug: {__MODULE__, %{test: self(), respond: respond}},
         ip: :loopback,
         port: 0,
         startup_log: false},
        id: make_ref()
      )

    pid = ExUnit.Callbacks.start_supervised!(spec)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{url: "http://localhost:#{port}/hook", port: port}
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, %{test: test, respond: respond}) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    send(test, {:webhook, %{headers: Map.new(conn.req_headers), body: body, host: conn.host}})
    respond.(conn)
  end
end
