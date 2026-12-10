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

  test "a timeline shows each time in UTC, whatever zone it comes in" do
    assigns = %{
      eastern: DateTime.new!(~D[2026-12-09], ~T[09:05:30], "America/New_York"),
      naive: ~N[2026-12-10 23:59:00]
    }

    html =
      parse(~H"""
      <.timeline>
        <:item at={@eastern} icon="hero-key-mini">Key created</:item>
        <:item at={@naive}>Key revoked</:item>
      </.timeline>
      """)

    assert html |> texts("time") |> Enum.map(&String.trim/1) ==
             ["2026-12-09 14:05 UTC", "2026-12-10 23:59 UTC"]

    assert html |> LazyHTML.query("time") |> LazyHTML.attribute("datetime") ==
             ["2026-12-09T14:05:30Z", "2026-12-10T23:59:00Z"]

    assert html |> LazyHTML.query(".ui-timeline-dot") |> Enum.count() == 1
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

  describe "table sort" do
    test "a sortable header links to its patch and states its direction" do
      assigns = %{rows: [%{email: "a@example.com", joined: "2026-12-01"}]}

      html =
        parse(~H"""
        <.table id="sorted" rows={@rows}>
          <:col :let={row} label="Email" sort={%{direction: :asc, patch: "/u?sort=email.desc"}}>
            {row.email}
          </:col>
          <:col :let={row} label="Joined" sort={%{direction: nil, patch: "/u?sort=joined.desc"}}>
            {row.joined}
          </:col>
          <:col :let={row} label="Plain">{row.email}</:col>
        </.table>
        """)

      [email, joined, plain] = LazyHTML.query(html, "thead th") |> Enum.to_list()

      assert LazyHTML.attribute(email, "aria-sort") == ["ascending"]
      assert email |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["/u?sort=email.desc"]
      assert email |> LazyHTML.query("a") |> LazyHTML.attribute("data-phx-link") == ["patch"]
      assert email |> LazyHTML.query(".hero-chevron-up-mini") |> Enum.count() == 1

      assert LazyHTML.attribute(joined, "aria-sort") == ["none"]
      assert joined |> LazyHTML.query(".hero-chevron-up-down-mini") |> Enum.count() == 1

      assert LazyHTML.attribute(plain, "aria-sort") == []
      assert plain |> LazyHTML.query("a") |> Enum.count() == 0
      assert LazyHTML.text(plain) =~ "Plain"
    end

    test "a descending column says so" do
      assigns = %{rows: [%{email: "a@example.com"}]}

      html =
        parse(~H"""
        <.table id="sorted" rows={@rows}>
          <:col :let={row} label="Email" sort={%{direction: :desc, patch: "/u"}}>{row.email}</:col>
        </.table>
        """)

      th = LazyHTML.query(html, "thead th")
      assert LazyHTML.attribute(th, "aria-sort") == ["descending"]
      assert th |> LazyHTML.query(".hero-chevron-down-mini") |> Enum.count() == 1
    end
  end
end
