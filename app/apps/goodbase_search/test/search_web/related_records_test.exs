defmodule GoodBase.SearchWeb.RelatedRecordsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias GoodBase.SearchWeb.Components

  test "the control gates short drafts and never includes the draft in its event" do
    attrs = %{id: "related", event: "check", query: "sensitive", min_chars: 10}
    short = render_component(&Components.related_records/1, attrs) |> LazyHTML.from_fragment()
    assert [_] = LazyHTML.query(short, "#related button[disabled]") |> Enum.to_list()
    html = render_component(&Components.related_records/1, %{attrs | min_chars: 9})
    refute html =~ "sensitive"

    assert [_] =
             LazyHTML.query(
               LazyHTML.from_fragment(html),
               "button[phx-click=check]:not([disabled])"
             )
             |> Enum.to_list()
  end

  test "duplicate checks accept 8000 trimmed scalars but not one more" do
    limit = String.duplicate("😀", 7998) <> "e\u0301"
    attrs = %{id: "related", event: "check", query: "  #{limit}\n"}
    valid = render_component(&Components.related_records/1, attrs) |> LazyHTML.from_fragment()
    assert [_] = LazyHTML.query(valid, "#related button:not([disabled])") |> Enum.to_list()

    invalid =
      render_component(&Components.related_records/1, %{attrs | query: limit <> "x"})
      |> LazyHTML.from_fragment()

    assert [_] = LazyHTML.query(invalid, "#related button[disabled]") |> Enum.to_list()
    assert LazyHTML.text(invalid) =~ "8,000 characters or fewer"
  end

  test "untitled passages use the source ID and records use their own ID" do
    row = %{resource: :docs, id: "doc7", title: "  ", path: nil}
    passage = Map.merge(row, %{id: "version:0", source_id: row.id, citation: 2, section: nil})

    marker = render_component(&Components.passage_citation/1, passage: passage)
    static = LazyHTML.query(LazyHTML.from_fragment(marker), ".ui-citation .sr-only")
    assert LazyHTML.text(static) == "Source 2: doc7"
    assert render_component(&Components.passage_sources/1, passages: [passage]) =~ "doc7"

    html =
      render_component(&Components.related_records/1,
        id: "related",
        event: "check",
        response: {:ok, %{data: [row], partial: false}}
      )

    assert LazyHTML.text(LazyHTML.from_fragment(html)) =~ "doc7"
  end

  test "citations and related links carry the same source" do
    row = %{
      resource: :docs,
      id: "1",
      title: "Billing",
      path: "/docs/1",
      citation: 1,
      section: "Refunds"
    }

    marker = render_component(&Components.passage_citation/1, passage: row)
    assert marker =~ ~s(aria-label="Source 1: Billing")

    for html <- [
          marker,
          render_component(&Components.passage_sources/1, passages: [row]),
          render_component(&Components.related_records/1,
            id: "related",
            event: "check",
            response: {:ok, %{data: [row], partial: false}}
          )
        ] do
      assert [_] =
               LazyHTML.query(LazyHTML.from_fragment(html), "a[href='/docs/1']") |> Enum.to_list()
    end
  end
end
