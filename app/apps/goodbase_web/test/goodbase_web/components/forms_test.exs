defmodule GoodBaseWeb.Components.FormsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import GoodBaseWeb.Components.Forms

  test "a radio choice group submits one value under its name and checks the picked one" do
    assigns = %{}

    html =
      ~H"""
      <.choice_group
        type="radio"
        legend="Plan"
        name="plan"
        selected="pro"
        options={[
          %{id: "plan-free", value: "free", label: "Free"},
          %{id: "plan-pro", value: "pro", label: "Pro"},
          %{id: "plan-team", value: "team", label: "Team"}
        ]}
      />
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    radios = LazyHTML.query(html, "input[type=radio]")
    assert LazyHTML.attribute(radios, "name") == ["plan", "plan", "plan"]
    assert html |> LazyHTML.query("input[checked]") |> LazyHTML.attribute("id") == ["plan-pro"]
    assert html |> LazyHTML.query("input[type=checkbox]") |> Enum.count() == 0
  end
end
