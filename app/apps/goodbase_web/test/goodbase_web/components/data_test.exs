defmodule GoodBaseWeb.Components.DataTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import GoodBaseWeb.Components.Data

  defp parse(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp texts(html, selector), do: html |> LazyHTML.query(selector) |> Enum.map(&LazyHTML.text/1)

  test "an avatar shows its image, or the upper-cased first letter of the name" do
    assigns = %{}

    html =
      parse(~H"""
      <.avatar name="ada@example.com" />
      <.avatar name="Grace" src="/g.png" />
      """)

    assert texts(html, ".ui-avatar > span") == ["A"]
    assert html |> LazyHTML.query(".ui-avatar img") |> LazyHTML.attribute("src") == ["/g.png"]
  end
end
