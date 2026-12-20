defmodule GoodBaseWeb.Components.CommandPaletteLayoutTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias GoodBaseWeb.Layouts

  test "renders no command palette when signed out", %{conn: conn} do
    for path <- ["/", "/users/log-in"] do
      html = conn |> get(path) |> html_response(200)
      doc = LazyHTML.from_document(html)

      assert Enum.empty?(LazyHTML.query(doc, "#command-palette"))
      assert Enum.empty?(LazyHTML.query(doc, "#command-palette-root"))
    end
  end

  test "mounts sticky command palette on signed-in app layout", %{conn: conn} do
    user = user_fixture()
    html = conn |> log_in_user(user) |> get("/") |> html_response(200)
    doc = LazyHTML.from_document(html)

    refute Enum.empty?(LazyHTML.query(doc, "[data-phx-sticky] #command-palette-root"))
  end

  test "mounts sticky palette, sets data-palette-account, and renders trigger on dashboard layout",
       %{conn: conn} do
    user = user_fixture()
    account = account_fixture(%{name: "Acme Corp"})
    account_user_fixture(user, account, :owner)

    html =
      conn
      |> log_in_user(user)
      |> get("/dashboard/accounts/#{account.slug}")
      |> html_response(200)

    doc = LazyHTML.from_document(html)

    refute Enum.empty?(LazyHTML.query(doc, "[data-phx-sticky] #command-palette-root"))

    assert LazyHTML.attribute(LazyHTML.query(doc, "#dashboard-layout"), "data-palette-account") ==
             [account.slug]

    refute Enum.empty?(LazyHTML.query(doc, "#dashboard-command-palette-trigger"))
  end

  test "mounts sticky palette and renders trigger on admin layout", %{conn: conn} do
    admin = superadmin_fixture()

    html =
      conn
      |> log_in_user(admin)
      |> get("/admin/debug-log")
      |> html_response(200)

    doc = LazyHTML.from_document(html)

    refute Enum.empty?(LazyHTML.query(doc, "[data-phx-sticky] #command-palette-root"))
    refute Enum.empty?(LazyHTML.query(doc, "#admin-command-palette-trigger"))
  end

  test "Layouts.command_palette_trigger/1 renders an accessible trigger button" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <Layouts.command_palette_trigger id="custom-trigger" class="w-48" />
      """)

    doc = LazyHTML.from_fragment(html)
    button = LazyHTML.query(doc, "button#custom-trigger[type='button']")

    assert LazyHTML.attribute(button, "aria-label") == ["Open command palette"]
    refute Enum.empty?(LazyHTML.query(doc, "button#custom-trigger [data-palette-shortcut]"))
  end
end
