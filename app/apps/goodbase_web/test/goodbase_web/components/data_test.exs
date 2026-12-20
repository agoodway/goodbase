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

  describe "code_block/1" do
    test "renders no header by default and shows language, title and copy button when set" do
      assigns = %{}

      plain =
        parse(~H"""
        <.code_block>
          <:line>mix phx.server</:line>
        </.code_block>
        """)

      assert LazyHTML.query(plain, ".code-block-header") |> Enum.count() == 0

      lang_only =
        parse(~H"""
        <.code_block language="bash">
          <:line>mix test</:line>
        </.code_block>
        """)

      assert LazyHTML.query(lang_only, ".code-block-header") |> Enum.count() == 1
      assert texts(lang_only, ".code-block-lang") == ["bash"]
      assert LazyHTML.query(lang_only, ".code-block-title") |> Enum.count() == 0

      full =
        parse(~H"""
        <.code_block
          id="cfg"
          title="config/runtime.exs"
          language="elixir"
          copy="config :app, :x, 1"
          copy_label="Copy snippet"
        >
          <:source>config :app, :x, 1</:source>
        </.code_block>
        """)

      assert texts(full, ".code-block-title") == ["config/runtime.exs"]
      assert texts(full, ".code-block-lang") == ["elixir"]

      copy_btn = LazyHTML.query(full, "#cfg-copy")
      assert LazyHTML.attribute(copy_btn, "data-copy-value") == ["config :app, :x, 1"]
      assert LazyHTML.attribute(copy_btn, "aria-label") == ["Copy snippet"]
    end

    test "raises when copy is set without id" do
      assigns = %{}

      assert_raise ArgumentError, ~r/requires an :id when :copy is set/, fn ->
        rendered_to_string(~H"""
        <.code_block copy="mix test">
          <:line>mix test</:line>
        </.code_block>
        """)
      end
    end
  end

  describe "steps/1 live plan & collapsible mode" do
    test "supports running and error states and wraps collapsible steps with a done counter" do
      assigns = %{}

      html =
        parse(~H"""
        <.steps id="plan-1" title="Agent plan" collapsible compact>
          <:step title="Inspect middleware" state="done" />
          <:step title="Pin HS256" state="running" />
          <:step title="Check legacy test" state="error" />
          <:step title="Run precommit" />
        </.steps>
        """)

      details = LazyHTML.query(html, "details#plan-1.ui-steps-box[open]")
      assert Enum.count(details) == 1
      [mounted] = LazyHTML.attribute(details, "phx-mounted")
      assert mounted =~ "ignore_attrs"
      assert mounted =~ "open"
      assert texts(html, ".ui-steps-title") == ["Agent plan"]
      assert html |> texts(".ui-steps-count") |> Enum.map(&String.trim/1) == ["1 / 4 done"]
      assert LazyHTML.query(html, "ol.ui-steps-compact") |> Enum.count() == 1
      assert LazyHTML.query(html, ".ui-step-running .ui-spinner") |> Enum.count() == 1
      assert LazyHTML.query(html, ".ui-step-error .hero-x-mark-micro") |> Enum.count() == 1
      assert html |> LazyHTML.query("li[aria-current=step]") |> LazyHTML.text() =~ "Pin HS256"
      assert html |> texts(".ui-step-running .sr-only") == ["In progress:"]
      assert html |> texts(".ui-step-error .sr-only") == ["Failed:"]
    end

    test "raises when collapsible is true without id" do
      assigns = %{}

      assert_raise ArgumentError, ~r/requires an :id when :collapsible is true/, fn ->
        rendered_to_string(~H"""
        <.steps collapsible>
          <:step title="One" state="done" />
        </.steps>
        """)
      end
    end
  end

  describe "run_list/1" do
    test "renders all four statuses and makes rows with inner content expandable details" do
      assigns = %{}

      html =
        parse(~H"""
        <.run_list id="runs" title="Agent runs" summary="1 active">
          <:run id="r-1" label="Search" status="running" detail="jwt.ex" elapsed="4s" />
          <:run id="r-2" label="Tests" status="done" detail="14 passed" elapsed="2s">
            <p>All green</p>
          </:run>
          <:run id="r-3" label="Lint" status="error" detail="exit 1" elapsed="1s" />
          <:run id="r-4" label="Deploy" status="pending" />
        </.run_list>
        """)

      assert texts(html, ".ui-run-list-title") == ["Agent runs"]
      assert texts(html, ".ui-run-list-summary") == ["1 active"]

      expandable = LazyHTML.query(html, "details#r-2.ui-run-expandable")
      assert Enum.count(expandable) == 1
      [mounted] = LazyHTML.attribute(expandable, "phx-mounted")
      assert mounted =~ "ignore_attrs"
      assert mounted =~ "open"

      assert LazyHTML.query(html, "details#r-2 .ui-run-details") |> LazyHTML.text() =~ "All green"
      assert LazyHTML.query(html, "details") |> Enum.count() == 1
      assert LazyHTML.query(html, ".ui-run-status-running .ui-spinner") |> Enum.count() == 1
      assert LazyHTML.query(html, ".ui-run-status-done .hero-check-micro") |> Enum.count() == 1
      assert LazyHTML.query(html, ".ui-run-status-error .hero-x-mark-micro") |> Enum.count() == 1
      assert LazyHTML.query(html, ".ui-run-status-pending .ui-run-dot") |> Enum.count() == 1
      assert texts(html, ".ui-run-status .sr-only") == ["Running", "Done", "Failed", "Pending"]
    end

    test "raises when an expandable run omits :id" do
      assigns = %{}

      assert_raise ArgumentError, ~r/requires an :id on expandable :run slots/, fn ->
        rendered_to_string(~H"""
        <.run_list id="runs">
          <:run label="Tests" status="done">
            <p>Expandable without id</p>
          </:run>
        </.run_list>
        """)
      end
    end
  end
end
