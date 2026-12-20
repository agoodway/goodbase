defmodule GoodBase.Issues.HookAdoptionTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.TestEnv
  alias GoodBaseWeb.Plugs.EndpointPlugs

  defmodule Neighbor do
    def init(opts), do: opts
    def call(conn, _), do: Plug.Conn.put_private(conn, :neighbor, true)
  end

  test "the enabled reporter loads one script", %{conn: conn} do
    put_env_on_exit(:goodbase_issues, :browser_enabled, true)
    put_env_on_exit(:goodbase_issues, :local_enabled, true)

    assert [_] =
             conn
             |> get("/")
             |> html_response(200)
             |> LazyHTML.from_document()
             |> LazyHTML.query(~s(head script[src="/gi/js/reporter.js"]))
             |> Enum.to_list()
  end

  test "browser intake halts before downstream parsing until its named forwarder is disabled" do
    key = :pre_parser_plugs
    put_env_on_exit(:goodbase_web, key, Application.fetch_env!(:goodbase_web, key))
    merge_keyword_env(:goodbase_web, key, downstream: {Neighbor, []})

    conn =
      Plug.Test.conn(:post, "/gi/errors/report", "{}")
      |> put_req_header("content-type", "application/json")

    assert %{halted: true} = handled = EndpointPlugs.call(conn, [])
    refute handled.private[:neighbor]

    merge_keyword_env(:goodbase_web, key, issues_browser_errors: false)
    assert %{halted: false, private: %{neighbor: true}} = EndpointPlugs.call(conn, [])
  end
end
