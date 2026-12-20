defmodule GoodBase.Search.ToolsTest do
  use GoodBaseWeb.MCPCase, async: false
  alias GoodBase.{Repo, Search, TestEnv}
  alias GoodBase.Search.{Tools, Vectors}

  defmodule Note do
    use Ecto.Schema

    schema "search_tool_notes" do
      field :account_id, Ecto.UUID
      field :title, :string
      field :body, :string
    end
  end

  defmodule Notes do
    use GoodBase.Search.Resource, schema: Note
    import Ecto.Query
    field :title
    field :body

    index do
      track(:explicit)
      retrieval(true)
      retrieval_content(& &1.body)
      chunk_by(:markdown)
      embeddings(true)
      external_embedding(true)
    end

    expose do
      mcp(only: [:search, :retrieve, :similar, :get_document, :get_passage])
      support(only: [:retrieve])
    end

    def query(scope), do: from(n in Note, where: n.account_id == ^scope.account.id)
  end

  defmodule Local do
    use GoodBase.Search.Resource, schema: Note
    field :title

    index do
      track(:explicit)
      retrieval(true)
      retrieval_content(fn note -> "Local only: " <> note.body end)
      embeddings(true)
    end

    def query(scope), do: Notes.query(scope)
  end

  defmodule Provider do
    @behaviour Torus.Embedding
    def embedding_model(opts), do: opts[:model]

    def generate(terms, _) do
      send(self(), {:embed, terms})
      if Process.get(:offline), do: raise("offline")

      for term <- terms do
        distance =
          cond do
            String.contains?(term, "Annual") -> 2.0
            String.contains?(term, "weekly") -> 0.5
            true -> 0.0
          end

        Pgvector.new([1.0, distance])
      end
    end
  end

  setup_all do
    GoodBase.MCPEnv.put_mcp_components([Tools])
  end

  setup :setup_mcp_account

  setup %{account: account, user: user} do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Notes, Local])

    TestEnv.put_env_on_exit(:goodbase_search, :tool_sources,
      mcp: [Notes],
      member: [Notes],
      public: []
    )

    TestEnv.put_env_on_exit(:goodbase_search, :transmission, %{Notes => [:hosted_llm]})
    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{})

    Repo.query!(
      "CREATE TEMP TABLE search_tool_notes (id int PRIMARY KEY, account_id uuid, title text, body text)"
    )

    Repo.query!(
      "INSERT INTO search_tool_notes VALUES (1, $1, 'Billing', '# Refunds\nReturn within 30 days\n# Plans\nAnnual only'), (2, $1, 'Payments', 'Refunds are processed weekly')",
      [Ecto.UUID.dump!(account.id)]
    )

    for row <- Repo.all(Note), do: Search.index!(Notes, row, sync: true)
    %{scope: %{account: account, user: user, account_user: %{id: "member"}}}
  end

  test "MCP refuses every source tool for a service account", %{account: account} do
    token = service_account_api_key_fixture(account, permissions: ["files:view"])

    for {tool, _scope, _permission, _superadmin} <- Tools.__mcp_access__() do
      conn = post_mcp(build_conn(), account, token, call(tool, 1))

      assert %{"code" => -32_003, "message" => "Missing permission: service account access"} =
               json_response(conn, 200)["error"]
    end
  end

  test "MCP resolves citations against the current version and rechecks access", %{mcp: mcp} do
    assert %{"data" => [%{"name" => "notes"}]} = call_tool(mcp, "list_sources")
    request = %{"resource" => "notes", "q" => "return"}
    assert %{"data" => [hit]} = call_tool(mcp, "search", request)
    refute Map.has_key?(hit, "content")
    assert %{"data" => [row]} = call_tool(mcp, "retrieve", request)
    assert row["citation"] == 1
    assert is_nil(row["title"])
    ref = Map.take(row, ~w(resource id source_id version position))

    assert %{"data" => [_, _]} =
             call_tool(mcp, "get_passage", Map.put(ref, "surrounding_chunks", 1))

    seed = Map.take(row, ~w(resource source_id))
    assert %{"data" => [_, _]} = call_tool(mcp, "get_document", seed)
    assert %{"data" => [%{"id" => "2"}]} = call_tool(mcp, "find_similar", seed)
    Repo.query!("UPDATE search_tool_notes SET body = 'New text' WHERE id = 1")
    Search.index!(Notes, Repo.get!(Note, 1), sync: true)
    conn = post_mcp(build_conn(), mcp.account, mcp.token, call("get_passage", 1, ref))
    assert json_response(conn, 200)["result"]["isError"]
    TestEnv.put_env_on_exit(:goodbase_search, :transmission, %{})
    assert %{"data" => []} = call_tool(mcp, "list_sources")
  end

  test "public support cannot use member sources", %{scope: scope} do
    [member] = Tools.support(fn -> scope end)
    [visitor] = Tools.support(fn -> %{account: scope.account} end)
    request = %{"resource" => "notes", "q" => "return"}
    assert {:ok, %{data: [_]}} = member.execute.(request)
    assert {:error, :unavailable} = visitor.execute.(request)
  end

  test "neighbor windows do not duplicate hits, exceed the cap or cross versions", %{scope: scope} do
    opts = [resource: Notes, surrounding_chunks: 1, count_mode: :estimated]
    assert {:ok, %{data: [first, second]}} = Search.retrieve(scope, "return annual", opts)
    assert first.version == second.version
    assert first.position != second.position

    assert {:ok, %{data: [_]}} =
             Search.retrieve(scope, "return annual", [max_per_document: 1] ++ opts)

    Repo.query!("DELETE FROM search_tool_notes WHERE id = 1")
    assert {:error, :unavailable} = Search.get_passage(scope, first)

    assert {:error, :unavailable} =
             Search.similar(scope, %Note{id: 1}, resource: Notes, strategy: :auto)
  end

  test "keyword retrieval and similarity work without a vector install", %{scope: scope} do
    opts = [resource: Notes, count_mode: :estimated]

    for strategy <- [:keyword, :auto] do
      assert {:ok, %{strategy: :keyword, warnings: [], partial: false, data: [_]}} =
               Search.retrieve(scope, "return", [strategy: strategy] ++ opts)
    end

    assert {:ok, %{strategy: :keyword, warnings: [%{reason: :disabled}], data: [_]}} =
             Search.retrieve(scope, "return", [strategy: :hybrid] ++ opts)

    assert {:error, :disabled} = Search.retrieve(scope, "return", [strategy: :semantic] ++ opts)

    assert {:error, {:validation, %{resource: :invalid}}} =
             Search.similar(scope, Repo.get!(Note, 1))

    assert {:ok, %{data: [%{id: "2"}]}} =
             Search.similar(scope, %Note{id: 1, body: "untrusted"}, resource: Notes)
  end

  describe "public retrieval with an external Torus provider" do
    @describetag :vectors
    if System.get_env("SEARCH_VECTOR_TEST") != "1",
      do: @describetag(skip: "requires priv/vector_migrations")

    setup do
      Search.index!(Local, Repo.get!(Note, 1), sync: true)

      Application.put_env(:goodbase_search, :embedding_models, %{
        "tools" => [
          provider: Provider,
          model: "test",
          dimensions: 2,
          distance: :l2_distance,
          cutoff: 1.0
        ]
      })

      assert {:ok, _} = Vectors.stage("tools")
      assert {:ok, _} = Vectors.reembed("tools")
      assert {:ok, %{active: "tools"}} = Vectors.activate("tools", evaluated: true)
      assert_received {:embed, documents}
      assert length(documents) == 3
      refute Enum.any?(documents, &String.contains?(&1, "Local only"))
      assert_received {:embed, ["configuration check"]}
      %{opts: [resource: Notes, count_mode: :estimated]}
    end

    test "mixed grants preserve both sources without transmitting the question", %{scope: scope} do
      for resources <- [[Notes, Local], [Local, Notes]] do
        opts = [resources: resources, count_mode: :estimated]

        for strategy <- [:auto, :hybrid] do
          assert {:ok,
                  %{
                    strategy: :keyword,
                    partial: true,
                    data: rows,
                    warnings: [%{reason: :external_embedding_denied}]
                  }} =
                   Search.retrieve(scope, "return", [strategy: strategy] ++ opts)

          assert Enum.sort(Enum.map(rows, & &1.resource)) == [:local, :notes]
        end

        assert {:error, :external_embedding_denied} =
                 Search.retrieve(scope, "return", [strategy: :semantic] ++ opts)

        assert {:error, :hosted_llm_denied} =
                 Search.retrieve(scope, "return", [strategy: :auto, hosted: true] ++ opts)

        assert {:error, :unavailable} =
                 Search.retrieve(scope, "return", [strategy: :auto, consumer: :mcp] ++ opts)
      end

      refute_received {:embed, _}
    end

    test "keyword, blank questions and inaccessible seeds bypass embeddings", %{
      scope: scope,
      opts: opts
    } do
      assert {:ok, %{strategy: :keyword, data: [_]}} = Search.retrieve(scope, "return", opts)
      assert {:ok, %{data: []}} = Search.retrieve(scope, "  ", [strategy: :auto] ++ opts)

      assert {:error, :unavailable} =
               Search.similar(scope, {:id, "404"}, resource: Notes, strategy: :auto)

      refute_received {:embed, _}
    end

    test "outages degrade hybrid but fail semantic retrieval", %{scope: scope, opts: opts} do
      Process.put(:offline, true)

      for strategy <- [:auto, :hybrid] do
        assert {:ok,
                %{
                  partial: true,
                  strategy: :keyword,
                  data: [_],
                  warnings: [%{reason: :embedding_provider_unavailable}]
                }} =
                 Search.retrieve(scope, "return", [strategy: strategy] ++ opts)

        assert_received {:embed, ["return"]}
      end

      assert {:error, :embedding_provider_unavailable} =
               Search.retrieve(scope, "return", [strategy: :semantic] ++ opts)

      assert_received {:embed, ["return"]}
    end

    test "hybrid keeps unembedded keyword hits and requires a separate rerank grant", %{
      scope: scope,
      opts: opts
    } do
      Repo.query!("UPDATE search_tool_notes SET body = 'Pending reimbursement' WHERE id = 2")
      Search.index!(Notes, Repo.get!(Note, 2), sync: true)
      rerank = fn _, _ -> flunk("denied reranking") end

      assert {:ok,
              %{
                strategy: :hybrid,
                partial: true,
                coverage: %{embedded: 2, total: 3},
                data: rows,
                warnings: [%{reason: :incomplete_coverage}, %{reason: :external_rerank_denied}]
              }} =
               Search.retrieve(scope, "pending", [strategy: :auto, reranker: rerank] ++ opts)

      assert Enum.sort(Enum.map(rows, & &1.source_id)) == ["1", "2"]
      assert_received {:embed, ["pending"]}
    end

    test "reranking accepts only a complete permutation of passage IDs", %{
      scope: scope,
      opts: opts
    } do
      Application.put_env(:goodbase_search, :transmission, %{Notes => [:external_rerank]})
      opts = [strategy: :semantic] ++ opts

      assert {:ok, %{strategy: :semantic, data: [first, second] = original}} =
               Search.retrieve(scope, "reimbursement", opts)

      assert [first.source_id, second.source_id] == ["1", "2"]
      reverse = fn "reimbursement", rows -> {:ok, Enum.reverse(Enum.map(rows, & &1.id))} end

      assert {:ok, %{warnings: [], data: [a, b]}} =
               Search.retrieve(scope, "reimbursement", [reranker: reverse] ++ opts)

      assert [{a.id, a.citation}, {b.id, b.citation}] == [{second.id, 1}, {first.id, 2}]

      for order <- [
            [first.id],
            [first.id, first.id],
            [second.id, "unknown"],
            [first.id, second.id, "extra"]
          ] do
        rerank = fn _, _ -> {:ok, order} end

        assert {:ok,
                %{partial: true, warnings: [%{reason: :reranker_unavailable}], data: ^original}} =
                 Search.retrieve(scope, "reimbursement", [reranker: rerank] ++ opts)
      end
    end
  end
end
