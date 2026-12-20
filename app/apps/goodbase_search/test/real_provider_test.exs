defmodule GoodBase.Search.RealProviderTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Repo, Search, TestEnv}
  alias GoodBase.Search.Vectors
  alias Torus.Embeddings.OpenAI

  @moduletag :real_provider
  if System.get_env("SEARCH_VECTOR_TEST") != "1" or
       System.get_env("SEARCH_REAL_PROVIDER_TEST") != "1" do
    @moduletag skip:
                 "requires vector migrations, SEARCH_VECTOR_TEST=1, SEARCH_REAL_PROVIDER_TEST=1 and OPENAI_API_KEY"
  end

  defmodule Guides do
    use GoodBase.Search.Collection, name: :real_provider_fixture, sync: :sync

    retrieval do
      embeddings(true)
      external_embedding(true)
    end

    def authorized?(_), do: true
    def can_write?(_, _), do: true
  end

  test "OpenAI ranks a paraphrased question against synthetic passages" do
    :ok = Sandbox.checkout(Repo)
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [])
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Guides])
    TestEnv.put_env_on_exit(:torus, OpenAI, token: System.fetch_env!("OPENAI_API_KEY"))

    # Reembedding spans accounts. Only use an empty fixture collection.
    assert [] ==
             Repo.query!(
               "SELECT 1 FROM search_documents WHERE resource='real_provider_fixture' LIMIT 1"
             ).rows

    scope = %{account: %{id: Ecto.UUID.generate()}}

    Search.index!(scope, Guides, %{
      id: "returns",
      content: "A refund is available within thirty days of purchase."
    })

    Search.index!(scope, Guides, %{
      id: "gardening",
      content: "Tomato seedlings need full sunlight and moist soil."
    })

    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{
      "openai-smoke" => [
        provider: OpenAI,
        model: "text-embedding-3-small",
        dimensions: 1536,
        cutoff: 2.0
      ]
    })

    assert {:ok, _} = Vectors.stage("openai-smoke")
    assert {:ok, _} = Vectors.reembed("openai-smoke")
    assert {:ok, _} = Vectors.activate("openai-smoke", evaluated: true)

    assert {:ok,
            %{
              strategy: :semantic,
              warnings: [],
              coverage: %{embedded: 2, total: 2},
              data: [%{source_id: "returns"}]
            }} =
             Search.retrieve(scope, "How long do I have to get my money back?",
               resource: Guides,
               strategy: :semantic,
               count_mode: :estimated,
               limit: 1
             )
  end
end
