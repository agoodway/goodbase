defmodule GoodBase.Search.PassagesTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.Search
  alias GoodBase.Search.{Indexed, Passages, Vectors}

  defmodule Note do
    use Ecto.Schema
    @primary_key {:note_id, Ecto.UUID, autogenerate: true}
    schema "search_passage_notes" do
      field :title, :string
      field :body, :string
    end
  end

  defmodule Notes do
    use GoodBase.Search.Resource, schema: Note, name: :passage_notes
    field :title

    index do
      track(:explicit)
      retrieval(true)
      retrieval_content(& &1.body)
      chunk_by(:tokens, max_tokens: 3, overlap: 1)
    end

    def query(_), do: Note
    def path(note), do: "/notes/#{note.note_id}"
  end

  defmodule Docs do
    use GoodBase.Search.Collection, name: :passage_docs, sync: :sync
    metadata([:url, :language])
    retrieval(do: chunk_by(:whole))
    def authorized?(_), do: true
    def can_write?(_, _), do: true
  end

  test "retrieval-only windows suppress overlaps without publishing human-index offsets" do
    Repo.query!(
      "CREATE TEMP TABLE search_passage_notes (note_id uuid PRIMARY KEY, title text, body text)"
    )

    note = Repo.insert!(%Note{title: "Title", body: "one two shared four five"})
    Search.index!(Notes, note, sync: true)
    opts = [resource: Notes, strategy: :keyword, count_mode: :estimated]

    assert {:ok, %{data: [hit]}} = Search.retrieve(%{}, "shared", opts)
    assert %{start: nil, end: nil} = hit
    assert hit.path == "/notes/#{note.note_id}"

    assert {:ok, [%{start: nil, end: nil}, %{start: nil, end: nil}]} =
             Search.retrieve(%{}, "shared", resource: Notes)

    assert {:ok, [first, second]} = Search.get_document(%{}, Notes, note.note_id)
    assert first.content == "one two shared"
    assert second.content == "shared four five"
    for row <- [first, second], do: assert(%{start: nil, end: nil} = row)
  end

  test "metadata-free candidates resolve only approved URLs from the cited active version" do
    scope = %{account: %{id: Ecto.UUID.generate()}}
    doc = %{id: "guide", content: "refund", metadata: %{url: "/terms", language: "en"}}
    Search.index!(scope, Docs, doc)
    {:ok, text, [{target, input}] = inputs} = Indexed.prepare(scope, "refund", resource: Docs)
    {:ok, [row], nil} = Vectors.retrieve(scope, inputs, text, :keyword, 1)
    assert row.metadata == %{}
    assert [hit] = Passages.select(scope, inputs, [row], [])
    assert hit.path == "/terms"
    refute Map.has_key?(hit, :metadata)

    unapproved = [{%{target | metadata: [:language]}, input}]
    assert [%{path: nil}] = Passages.select(scope, unapproved, [row], [])

    Search.index!(scope, Docs, %{doc | metadata: %{url: "/updated"}})
    assert [] = Passages.select(scope, inputs, [row], [])
  end
end
