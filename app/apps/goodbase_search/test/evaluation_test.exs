defmodule GoodBase.Search.EvaluationTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.Search
  alias GoodBase.Search.Evaluation
  alias Mix.Tasks.Goodbase.Search.Evaluate

  defmodule Guides do
    use GoodBase.Search.Collection, name: :evaluation_guides, sync: :sync

    retrieval do
      chunk_by(:markdown, max_tokens: 512, overlap: 64)
      strategy(:keyword)
    end

    def authorized?(scope), do: scope.reader
    def can_write?(_, _), do: true
  end

  defmodule Turns do
    @behaviour GoodBase.Search.Chunker
    def chunk(text, _opts), do: [%{text: text}]
  end

  defmodule Transcripts do
    use GoodBase.Search.Collection, name: :evaluation_transcripts

    retrieval do
      chunk_by(Turns, bounds: {1, 10})
    end

    def authorized?(_), do: true
  end

  def suite do
    scope = %{account: %{id: "10621a86-b587-4ecd-a56a-b0cd40aafeac"}, reader: true}

    {scope,
     [
       resource: Guides,
       k: 5,
       unit: :source,
       corpus_version: "guides-v1",
       scope_version: "reader-v1",
       cases: [
         %{query: "INV1042", expected: ["invoice"]},
         %{query: "Can I get my money back?", expected: ["refunds"]},
         %{query: "refund", expected: ["refunds", "returns"], denied: ["denied"]},
         %{query: "parental leave", expected: []}
       ]
     ]}
  end

  setup do
    {scope, opts} = suite()

    for {id, body} <- [
          {"invoice", "INV1042 refund refund"},
          {"refunds", "# Terms\nRefund\n# Timing\nRefund"},
          {"returns", "Return policy"}
        ] do
      {:ok, _} = Search.index(scope, Guides, %{id: id, content: body, format: "markdown"})
    end

    other = put_in(scope.account.id, Ecto.UUID.generate())

    {:ok, _} =
      Search.index(other, Guides, %{
        id: "denied",
        content: String.duplicate("refund parental INV1042 ", 10)
      })

    %{scope: scope, opts: opts}
  end

  test "keyword baseline deduplicates overlapping passages and counts missing slots", %{
    scope: scope,
    opts: opts
  } do
    assert {:ok, report} = Evaluation.run(scope, opts)
    assert %{recall: 0.5, precision: 0.2, reciprocal_rank: 0.5} = Enum.at(report.cases, 2)

    assert %{
             recall: 0.5,
             mrr: 0.5,
             positive_misses: 1,
             empty_result_rate: 1.0,
             false_positives: 0
           } = report.metrics

    assert_in_delta report.metrics.precision, 2 / 15, 0.00001
    assert report.usage.calls == 0
    refute inspect(report) =~ "INV1042"

    GoodBase.TestEnv.put_env_on_exit(:goodbase_search, :evaluations, %{"guides" => __MODULE__})

    output =
      ExUnit.CaptureIO.capture_io(fn -> Evaluate.run(["guides"]) end)

    decoded = Jason.decode!(output)
    assert decoded["metrics"]["recall"] == 0.5

    assert decoded["config"]["chunker"] == %{
             "mode" => "markdown",
             "options" => %{"max_tokens" => 512, "overlap" => 64}
           }
  end

  test "mean context usage includes empty answers and counts the citation", %{
    scope: scope,
    opts: opts
  } do
    [row] = Search.retrieve!(scope, "INV1042", resource: Guides)
    text = "[1] evaluation_guides · invoice · #{row.version}:0\nINV1042 refund refund"
    budget = ceil(byte_size(text) / 4)
    cases = [%{query: "INV1042", expected: ["invoice"]}, %{query: "absent", expected: []}]
    opts = Keyword.merge(opts, strategy: :keyword, max_tokens: budget, cases: cases)

    assert {:ok, report} = Evaluation.run(scope, opts)
    assert [%{context_tokens: ^budget}, %{context_tokens: 0}] = report.cases
    assert report.metrics.mean_context_utilization == 0.5
  end

  test "custom chunker options need not implement Jason.Encoder", %{scope: scope, opts: opts} do
    assert {:ok, report} = Evaluation.run(scope, Keyword.put(opts, :resource, Transcripts))
    config = Jason.decode!(Jason.encode!(report))["config"]["chunker"]
    assert config["mode"] == Atom.to_string(Turns)
    assert config["options"] =~ "bounds"
  end

  test "negative errors do not earn abstention and absent metrics stay unavailable", %{
    scope: scope,
    opts: opts
  } do
    negative = Keyword.put(opts, :cases, [%{query: "refund", expected: []}])

    assert {:ok, %{metrics: %{false_positives: 1, recall: nil, mrr: nil}}} =
             Evaluation.run(scope, negative)

    assert {:error, {:retrieval_failed, %{metrics: %{empty_result_rate: +0.0, errors: 1}}}} =
             Evaluation.run(%{scope | reader: false}, negative)

    assert {:error, :invalid_limit} = Evaluation.run(scope, Keyword.put(opts, :k, 0))

    assert {:error, :approval_required} =
             Evaluation.run(scope, Keyword.put(opts, :strategy, :hybrid))
  end

  test "deduplication precedes K and denied candidates fail even beyond K", %{
    scope: scope,
    opts: opts
  } do
    {:ok, _} =
      Search.index(scope, Guides, %{
        id: "invoice",
        content: "# Refund\nFirst\n# Refund\nSecond",
        format: "markdown"
      })

    example = %{query: "refund", expected: ["refunds"]}

    assert {:ok, %{metrics: %{mrr: 0.5}}} =
             Evaluation.run(scope, Keyword.merge(opts, k: 2, cases: [example]))

    denied = Map.put(example, :denied, ["refunds"])

    assert {:error, {:unauthorized, _}} =
             Evaluation.run(scope, Keyword.merge(opts, k: 1, cases: [denied]))
  end

  test "passage judgments are version-specific", %{scope: scope, opts: opts} do
    [row] = Search.retrieve!(scope, "INV1042", resource: Guides)
    judgments = [%{query: "INV1042", expected: [{row.id, row.version, row.position}]}]
    passage = Keyword.merge(opts, unit: :passage, cases: judgments)

    assert {:ok, %{metrics: %{recall: 1.0, empty_result_rate: nil}}} =
             Evaluation.run(scope, passage)

    {:ok, _} = Search.index(scope, Guides, %{id: row.id, content: "INV1042 revised"})
    assert {:ok, %{metrics: %{recall: +0.0}}} = Evaluation.run(scope, passage)
  end
end
