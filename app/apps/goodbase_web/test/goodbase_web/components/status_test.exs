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
end
