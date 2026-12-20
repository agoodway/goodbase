defmodule GoodBase.Search.ProviderComparisonTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.{Search, TestEnv}
  alias GoodBase.Search.{Evaluation, Vectors}
  alias GoodBase.SearchExample.{Handbook, MiniLM, WordBuckets}

  if System.get_env("SEARCH_VECTOR_TEST") != "1" do
    @moduletag skip: "requires vector migrations and SEARCH_VECTOR_TEST=1"
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [])
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Handbook])
    scope = %{account: %{id: Ecto.UUID.generate()}, reader: true}

    for {id, content} <- Handbook.documents() do
      Search.index!(scope, Handbook, %{id: id, content: content})
    end

    Search.index!(put_in(scope.account.id, Ecto.UUID.generate()), Handbook, %{
      id: "private",
      content: "INV1042 INV1042 INV1042 refund refund parental leave"
    })

    %{scope: scope}
  end

  test "deterministic lexical vectors exercise all strategies without a model", %{scope: scope} do
    reports = compare(scope, WordBuckets, 0.8)
    assert hd(reports.keyword.cases).reciprocal_rank == 1.0
    assert Enum.at(reports.keyword.cases, 2).recall == 1.0
    assert hd(reports.semantic.cases).recall == 1.0
    assert hd(reports.hybrid.cases).recall == 1.0
  end

  unless System.get_env("SEARCH_MINILM_DIR") do
    @tag skip: "requires local MiniLM weights and Python environment"
  end

  test "offline MiniLM retrieves paraphrases missed by keyword", %{scope: scope} do
    MiniLM.start(System.fetch_env!("SEARCH_MINILM_DIR"))
    reports = compare(scope, MiniLM, 0.65)

    assert %{case_number: 7, recall: +0.0} = Enum.at(reports.keyword.cases, 6)
    assert %{case_number: 7, reciprocal_rank: 1.0} = Enum.at(reports.semantic.cases, 6)
  end

  defp compare(scope, provider, cutoff) do
    model = provider.embedding_model([])

    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{
      model => [
        provider: provider,
        model: model,
        dimensions: 384,
        cutoff: cutoff,
        external: false
      ]
    })

    assert {:ok, _} = Vectors.stage(model)
    assert {:ok, _} = Vectors.reembed(model)
    assert {:ok, _} = Vectors.activate(model, evaluated: true)
    suite = Handbook.suite()

    for strategy <- [:keyword, :semantic, :hybrid], into: %{} do
      opts =
        Keyword.merge(suite,
          strategy: strategy,
          approve_external: true,
          model: model,
          cutoff: cutoff
        )

      assert {:ok, %{degraded: false} = report} = Evaluation.run(scope, opts)
      assert report.metrics.errors == 0

      if strategy == :keyword do
        assert report.usage.calls == 0
      else
        assert report.usage.calls == length(suite[:cases])
        assert report.usage.token_count_estimated
        assert Enum.all?(report.cases, &(&1.coverage == %{embedded: 17, total: 17}))
      end

      if System.get_env("SEARCH_EVALUATION_REPORT") == "1" do
        IO.puts(["\n", Jason.encode!(put_in(report.usage.cost, 0))])
      end

      {strategy, report}
    end
  end
end
