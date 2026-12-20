defmodule GoodBase.IssuesWeb.Plugs.HealthForward do
  @moduledoc """
  Opt-in pre-parser endpoint plug that forwards `/gi/health` to
  `GoodBase.IssuesWeb.HealthRouter`.

  Off by default so health details are not exposed on public routes unless
  explicitly enabled:

      config :goodbase_web, :pre_parser_plugs,
        issues_health: {GoodBase.IssuesWeb.Plugs.HealthForward, []}
  """

  @behaviour Plug

  alias GoodBase.IssuesWeb.HealthRouter

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["gi", "health"]} = conn, _opts) do
    forwarded = %{
      conn
      | script_name: conn.script_name ++ ["gi"],
        path_info: ["health"]
    }

    forwarded
    |> HealthRouter.call(HealthRouter.init([]))
    |> Plug.Conn.halt()
  end

  def call(conn, _opts), do: conn
end
