defmodule GoodBase.Analytics.HookAdoptionTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.TestEnv

  def marker(_), do: "downstream-head-marker"

  test "one client script shares the head with an independent downstream contribution" do
    put_env_on_exit(:goodbase_web, :root_head, Application.fetch_env!(:goodbase_web, :root_head))
    merge_keyword_env(:goodbase_web, :root_head, downstream: {__MODULE__, :marker})
    html = build_conn() |> get("/") |> html_response(200)
    assert html =~ "downstream-head-marker"

    assert [_] =
             html
             |> LazyHTML.from_document()
             |> LazyHTML.query(~s(head script[src="/ga/js/good-analytics.js"]))
             |> Enum.to_list()

    merge_keyword_env(:goodbase_web, :root_head, analytics: false)
    disabled = build_conn() |> get("/") |> html_response(200)
    refute disabled =~ "/ga/js/good-analytics.js"
    assert disabled =~ "downstream-head-marker"
  end
end
