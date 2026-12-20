defmodule GoodBaseWeb.Components.ChartsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import GoodBaseWeb.Components.Charts

  defp parse(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp texts(html, selector), do: html |> LazyHTML.query(selector) |> Enum.map(&LazyHTML.text/1)

  defp styles(html, selector),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute("style")

  test "a bar chart scales bars to the largest value and lists every value for screen readers" do
    assigns = %{
      points: [
        %{label: "Mon", value: 300},
        %{label: "Tue", value: 1200},
        %{label: "Wed", value: 0},
        %{label: "Thu", value: 600}
      ]
    }

    html =
      parse(~H"""
      <.bar_chart id="c" label="Visitors per day" points={@points} />
      """)

    assert styles(html, ".ui-chart-fill") ==
             ["height: 25.0%", "height: 100.0%", "height: 0.0%", "height: 50.0%"]

    assert html |> texts(".ui-chart-scale span") |> Enum.map(&String.trim/1) == ["1,200", "0"]
    assert html |> texts(".ui-chart-axis span") == ["Mon", "Tue", "Thu"]
    assert texts(html, "caption") == ["Visitors per day"]
    assert texts(html, "tbody th") == ["Mon", "Tue", "Wed", "Thu"]
    assert texts(html, "tbody td") == ["300", "1,200", "0", "600"]
    assert texts(html, ".ui-chart-empty") == []
  end

  test "a bar chart of zeros says there is no data" do
    assigns = %{points: [%{label: "Mon", value: 0}, %{label: "Tue", value: 0}]}

    html =
      parse(~H"""
      <.bar_chart id="c" label="Errors" points={@points} empty="Nothing yet." />
      """)

    assert texts(html, ".ui-chart-empty") == ["Nothing yet."]
    assert html |> texts(".ui-chart-scale span") |> Enum.map(&String.trim/1) == ["", "0"]
    assert styles(html, ".ui-chart-fill") == ["height: 0%", "height: 0%"]
  end

  test "a bar list sizes each bar by its share of the top row" do
    assigns = %{rows: [%{label: "google", value: 2500}, %{label: "Direct", value: 1000}]}

    html =
      parse(~H"""
      <.bar_list id="l" label="Source" value_label="Visitors" rows={@rows} />
      """)

    assert texts(html, "th") == ["Source", "Visitors"]
    assert texts(html, ".ui-bar-list-text") == ["google", "Direct"]
    assert texts(html, "td.ui-bar-list-value") == ["2,500", "1,000"]
    assert styles(html, ".ui-bar-list-fill") == ["width: 100.0%", "width: 40.0%"]
  end

  test "an empty bar list shows its empty text and no table" do
    assigns = %{}

    html =
      parse(~H"""
      <.bar_list id="l" label="Source" value_label="Visitors" rows={[]} />
      """)

    assert texts(html, ".ui-bar-list-empty") == ["No data in this range."]
    assert texts(html, "table") == []
  end
end
