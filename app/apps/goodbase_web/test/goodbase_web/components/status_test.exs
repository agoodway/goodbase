defmodule GoodBaseWeb.Components.StatusTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import GoodBaseWeb.Components.Status

  test "only a labelled spinner reaches screen readers, as a status" do
    assigns = %{}

    html =
      ~H"""
      <div id="plain"><.spinner /></div>
      <div id="labelled"><.spinner label="Loading entries" /></div>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert html |> LazyHTML.query("#plain .ui-spinner") |> LazyHTML.attribute("aria-hidden") == [
             "true"
           ]

    assert html |> LazyHTML.query("#plain [role=status]") |> Enum.count() == 0

    labelled = LazyHTML.query(html, "#labelled [role=status]")
    assert LazyHTML.text(labelled) =~ "Loading entries"

    assert LazyHTML.attribute(labelled, "aria-hidden") == []
  end

  describe "meter/1" do
    test "clamps values, applies warning and error thresholds, and renders popover details" do
      assigns = %{}

      html =
        ~H"""
        <.meter id="m-ok" label="Context" value={40} max={100} valuetext="40k / 100k" show_percent />
        <.meter id="m-warn" label="Quota" value={80} max={100} show_percent />
        <.meter id="m-err" label="Storage" value={150} max={100} show_percent>
          <p class="text-xs">Breakdown row</p>
        </.meter>
        <.meter id="m-neg" label="Credits" value={-5} max={100} show_percent />
        <.meter id="m-zero" label="Empty" value={-5} max={0} show_percent />
        <.meter id="m-custom" label="Custom" value={50} max={100} warn_at={40} error_at={60} />
        """
        |> rendered_to_string()
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(html, "#m-ok-trigger.ui-meter-primary") |> Enum.count() == 1
      assert LazyHTML.query(html, "#m-ok-trigger .ui-meter-percent") |> LazyHTML.text() == "40%"

      assert LazyHTML.query(html, "#m-ok [role=meter]") |> LazyHTML.attribute("aria-valuetext") ==
               ["40k / 100k"]

      assert LazyHTML.query(html, "#m-warn-trigger.ui-meter-warning") |> Enum.count() == 1
      assert LazyHTML.query(html, "#m-warn .ui-meter-status") |> LazyHTML.text() == "Near limit"

      assert LazyHTML.query(html, "#m-err-trigger.ui-meter-error") |> Enum.count() == 1
      assert LazyHTML.query(html, "#m-err-trigger .ui-meter-percent") |> LazyHTML.text() == "100%"

      assert LazyHTML.query(html, "#m-err [role=meter]") |> LazyHTML.attribute("aria-valuenow") ==
               ["100"]

      assert LazyHTML.query(html, "#m-err .ui-meter-status") |> LazyHTML.text() == "At limit"
      assert LazyHTML.query(html, "#m-err") |> LazyHTML.text() =~ "Breakdown row"

      assert LazyHTML.query(html, "#m-neg-trigger .ui-meter-percent") |> LazyHTML.text() == "0%"

      assert LazyHTML.query(html, "#m-neg [role=meter]") |> LazyHTML.attribute("aria-valuenow") ==
               ["0"]

      assert LazyHTML.query(html, "#m-neg") |> LazyHTML.text() =~ "0 / 100 (0%)"

      assert LazyHTML.query(html, "#m-zero-trigger .ui-meter-percent") |> LazyHTML.text() == "0%"

      assert LazyHTML.query(html, "#m-custom-trigger.ui-meter-warning") |> Enum.count() == 1
      assert LazyHTML.query(html, "#m-custom-trigger .ui-meter-percent") |> Enum.count() == 0
    end
  end
end
