defmodule GoodBaseWeb.ErrorJSONTest do
  use GoodBaseWeb.ConnCase, async: true

  test "renders 404" do
    assert GoodBaseWeb.ErrorJSON.render("404.json", %{}) == %{errors: %{detail: "Not Found"}}
  end

  test "401 asks for a credential without naming one kind" do
    assert GoodBaseWeb.ErrorJSON.render("401.json", %{}) ==
             %{errors: %{detail: "Unauthorized - valid credential required"}}
  end

  test "renders 500" do
    assert GoodBaseWeb.ErrorJSON.render("500.json", %{}) ==
             %{errors: %{detail: "Internal Server Error"}}
  end
end
