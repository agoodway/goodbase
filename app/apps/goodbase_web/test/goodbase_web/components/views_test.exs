defmodule GoodBaseWeb.Components.ViewsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import GoodBaseWeb.Components.Views

  defp parse(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  defp attr_of(html, selector, name),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp text(html, selector), do: html |> LazyHTML.query(selector) |> LazyHTML.text()

  defp view(id, label, current \\ false),
    do: %{id: id, label: label, patch: "/list?view=#{id}", current: current}

  describe "view_nav/1" do
    test "a menu groups the views, leaves out empty groups and marks the current one" do
      assigns = %{
        built_in: [view("all", "All", true), view("open", "Open")],
        personal: [view("mine", "Mine")]
      }

      html =
        parse(~H"""
        <.view_nav id="nav" built_in={@built_in} personal={@personal} />
        """)

      assert text(html, ".ui-menu-label") =~ "Views"
      assert text(html, ".ui-menu-label") =~ "Just me"
      refute text(html, ".ui-menu-label") =~ "Everyone"
      assert attr_of(html, "a#all", "aria-current") == ["true"]
      assert attr_of(html, "a#open", "aria-current") == []
      assert attr_of(html, "a#mine", "href") == ["/list?view=mine"]
      assert attr_of(html, "#nav-trigger", "aria-label") == ["Views, current: All"]
    end

    test "a list is a navigation for a sidebar" do
      assigns = %{built_in: [view("all", "All")], account: [view("team", "Team", true)]}

      html =
        parse(~H"""
        <.view_nav id="nav" layout="list" built_in={@built_in} account={@account} />
        """)

      assert count(html, "nav#nav[aria-label=Views]") == 1
      assert count(html, "#nav-account a") == 1
      assert attr_of(html, "a#team", "aria-current") == ["page"]
      assert count(html, "#nav-personal") == 0
    end
  end

  describe "view_bar/1" do
    test "unmodified shows no actions" do
      assigns = %{}
      html = parse(~H|<.view_bar id="bar" name="Open orders" savable />|)
      assert text(html, "h2#bar-name") =~ "Open orders"
      assert count(html, "#bar-modified, #bar-save, #bar-save-as, #bar-reset") == 0
    end

    test "modified shows Save only when savable" do
      assigns = %{}

      html =
        parse(~H"""
        <.view_bar id="bar" name="Open" modified savable>
          <:views><span id="switcher">Switch</span></:views>
        </.view_bar>
        """)

      assert count(html, "#bar-modified") == 1
      assert count(html, "#bar-save") == 1
      assert count(html, "#bar-save-as") == 1
      assert count(html, "#bar-reset") == 1
      assert count(html, "#switcher") == 1
      assert count(html, "h2#bar-name") == 0

      html = parse(~H|<.view_bar id="bar" name="All" modified />|)
      assert count(html, "#bar-save") == 0
      assert count(html, "#bar-save-as") == 1
    end
  end

  describe "save_view_dialog/1" do
    test "offers Just me or Everyone only with show_owner" do
      assigns = %{form: to_form(%{"name" => "Open", "owner" => "account"}, as: :view)}

      html = parse(~H|<.save_view_dialog id="save" form={@form} show_owner />|)
      assert attr_of(html, "#save-name", "value") == ["Open"]
      assert attr_of(html, "#save-owner-account", "checked") != []
      assert attr_of(html, "#save-owner-personal", "checked") == []
      assert attr_of(html, "#save-owner-account", "name") == ["view[owner]"]

      html = parse(~H|<.save_view_dialog id="save" form={@form} />|)
      assert count(html, "#save-owner-account") == 0
    end
  end

  test "delete_view_dialog/1 names the view and says everyone loses it" do
    assigns = %{}
    html = parse(~H|<.delete_view_dialog id="delete" name="Open orders" />|)
    assert text(html, "#delete") =~ "Open orders"
    assert text(html, "#delete") =~ "everyone in the account"
    assert attr_of(html, "#delete-confirm", "phx-click") == ["confirm_delete_view"]
  end

  describe "manage_views/1" do
    test "moves stay within a group, and an end can't move further" do
      assigns = %{
        views: [
          %{id: "a1", name: "Shared one", user_id: nil},
          %{id: "a2", name: "Shared two", user_id: nil},
          %{id: "p1", name: "Mine", user_id: "u"}
        ]
      }

      html = parse(~H|<.manage_views id="manage" views={@views} announcement="Moved." />|)

      assert attr_of(html, "#manage-up-a1", "aria-disabled") == ["true"]
      assert attr_of(html, "#manage-up-a1", "phx-click") == []
      assert attr_of(html, "#manage-down-a1", "aria-disabled") == []
      assert attr_of(html, "#manage-down-a1", "phx-click") == ["move_view"]
      assert attr_of(html, "#manage-down-a2", "aria-disabled") == ["true"]
      # The only personal view is both first and last of its group.
      assert attr_of(html, "#manage-up-p1", "aria-disabled") == ["true"]
      assert attr_of(html, "#manage-down-p1", "aria-disabled") == ["true"]
      assert attr_of(html, "#manage-delete-p1", "aria-label") == ["Delete Mine"]
      # Delete closes the popover before the page opens its confirmation.
      [click] = attr_of(html, "#manage-delete-p1", "phx-click")
      assert click =~ "ui:popover"
      assert click =~ ~s("delete_view")
      assert click =~ ~s("p1")
      assert text(html, "#manage-row-a1") =~ "Everyone"
      refute text(html, "#manage-row-p1") =~ "Everyone"
      assert attr_of(html, "#manage-announcement", "aria-live") == ["polite"]
    end

    test "says so when there is nothing to manage" do
      assigns = %{}
      html = parse(~H|<.manage_views id="manage" views={[]} />|)
      assert count(html, "#manage-empty") == 1
    end
  end

  test "column_picker/1 locks required columns and lists the others" do
    assigns = %{
      options: [
        {"email", "Email"},
        {"roles", "Roles"},
        {"joined", "Joined"},
        {"confirmed", "Confirmed"}
      ]
    }

    html =
      parse(~H"""
      <.column_picker
        id="cols"
        options={@options}
        columns={~w(email roles joined)}
        required={["email"]}
      />
      """)

    assert html |> LazyHTML.query("#cols-shown li") |> LazyHTML.attribute("id") ==
             ["cols-column-email", "cols-column-roles", "cols-column-joined"]

    assert attr_of(html, "#cols-toggle-email", "disabled") != []
    assert count(html, "#cols-up-email, #cols-down-email") == 0
    # Nothing moves above a required column, and the last can't move down.
    assert attr_of(html, "#cols-up-roles", "aria-disabled") == ["true"]
    assert attr_of(html, "#cols-down-roles", "phx-click") == ["move_column"]
    assert attr_of(html, "#cols-down-joined", "aria-disabled") == ["true"]
    assert attr_of(html, "#cols-toggle-confirmed", "checked") == []
    assert attr_of(html, "#cols-toggle-confirmed", "phx-value-column") == ["confirmed"]
  end
end
