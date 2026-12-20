defmodule GoodBaseWeb.Components.PageTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import GoodBaseWeb.Components.Page

  defp render_tabs(assigns) do
    ~H"""
    <.tabs id="t" label="Format" selected={@selected}>
      <:tab :if={@html?} id="html" label="HTML">html-body</:tab>
      <:tab id="text" label="Text">text-body</:tab>
      <:tab id="raw" label="Raw">raw-body</:tab>
    </.tabs>
    """
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  defp attr_of(html, selector, name),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  test "shows only the selected tab's panel and makes only that tab focusable" do
    html = render_tabs(%{selected: "text", html?: true})

    assert attr_of(html, "[role=tab]", "aria-selected") == ["false", "true", "false"]
    assert attr_of(html, "[role=tab]", "tabindex") == ["-1", "0", "-1"]
    assert attr_of(html, "#t-text", "hidden") == []
    assert attr_of(html, "#t-html", "hidden") == [""]
    assert attr_of(html, "#t-raw", "hidden") == [""]
  end

  test "each tab controls its panel, and the panel is named by its tab" do
    html = render_tabs(%{selected: nil, html?: true})

    for tab <- ~w(html text raw) do
      assert attr_of(html, "#t-#{tab}-tab", "aria-controls") == ["t-#{tab}"]
      assert attr_of(html, "#t-#{tab}", "aria-labelledby") == ["t-#{tab}-tab"]
    end
  end

  test "selects the first rendered tab when none is named" do
    html = render_tabs(%{selected: nil, html?: false})

    assert attr_of(html, "[role=tab]", "id") == ["t-text-tab", "t-raw-tab"]
    assert attr_of(html, "#t-text-tab", "aria-selected") == ["true"]
    assert attr_of(html, "#t-text", "hidden") == []
  end
end
