defmodule GoodBaseWeb.Design.VisualSystemTest do
  @moduledoc """
  Guards the rules in `DESIGN.md` that a scan can check: colours come from
  theme tokens, and pages use the shared components instead of
  hand-written daisyUI markup.
  """
  use ExUnit.Case, async: true

  @app_root Path.expand("../../..", __DIR__)
  @templates Path.wildcard(Path.join(@app_root, "lib/goodbase_web/**/*.{ex,heex}"))
  @css Path.join(@app_root, "assets/css/app.css")

  test "templates follow the shared visual system" do
    assert length(@templates) > 10
    GoodBaseWeb.DesignGuards.assert_templates!(@templates)
  end

  test "the stylesheet uses no hex colours" do
    GoodBaseWeb.DesignGuards.assert_css!(@css)
  end

  @tag :tmp_dir
  test "a sibling tree gets actionable file and line details", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "page.heex"), ~s(<button class="btn">Save</button>))

    assert_raise ExUnit.AssertionError, ~r/page.heex:1/, fn ->
      GoodBaseWeb.DesignGuards.assert_templates!(dir)
    end
  end
end
