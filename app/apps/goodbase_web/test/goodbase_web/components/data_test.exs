defmodule GoodBaseWeb.Components.DataTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import GoodBaseWeb.Components.Data

  defp parse(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp texts(html, selector), do: html |> LazyHTML.query(selector) |> Enum.map(&LazyHTML.text/1)

  test "steps keep their numbers, check done ones and mark the current one" do
    assigns = %{}

    html =
      parse(~H"""
      <.steps>
        <:step title="Create a key" state="done">Body one</:step>
        <:step title="Call the API" state="current">Body two</:step>
        <:step title="Read the docs" />
      </.steps>
      """)

    assert html |> texts(".ui-step-marker") |> Enum.map(&String.trim/1) == ["", "2", "3"]

    assert html
           |> LazyHTML.query(".ui-step-done .ui-step-marker .hero-check-micro")
           |> Enum.count() == 1

    assert html |> LazyHTML.query("li[aria-current=step]") |> LazyHTML.text() =~ "Call the API"
    assert html |> texts(".ui-step-done .sr-only") == ["Done:"]
    assert html |> LazyHTML.query(".ui-step-body") |> Enum.count() == 2
  end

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

  test "stats pair each label with its value and optional description" do
    assigns = %{}

    html =
      parse(~H"""
      <.stats>
        <:stat label="Members">12</:stat>
        <:stat label="Requests today" description="+8% on yesterday">4,210</:stat>
      </.stats>
      """)

    assert texts(html, "dt") == ["Members", "Requests today"]
    assert html |> texts(".ui-stat-value") |> Enum.map(&String.trim/1) == ["12", "4,210"]
    assert texts(html, ".ui-stat-description") == ["+8% on yesterday"]
  end
end
