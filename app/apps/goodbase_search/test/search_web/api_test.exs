defmodule GoodBase.SearchWeb.ApiTest do
  use GoodBaseWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import GoodBase.AccountsFixtures

  require Logger

  alias GoodBase.Oauth.Provisioning
  alias GoodBase.{Repo, TestEnv}
  alias GoodBase.Search.{Limits, Vectors}
  alias GoodBaseWeb.{ApiSpec, OauthFlow}
  alias Mix.Tasks.Goodbase.Search.Gen.Types

  defmodule Note do
    use Ecto.Schema

    schema "search_api_notes" do
      field :customer_id, :integer
      field :body, :string
    end
  end

  defmodule Customer do
    use Ecto.Schema

    schema "search_api_customers" do
      field :account_id, :binary_id
      field :name, :string
      field :status, :string
      has_one :note, Note
    end
  end

  defmodule Project do
    use Ecto.Schema

    schema "search_api_projects" do
      field :account_id, :binary_id
      field :name, :string
      field :status, :string
    end
  end

  defmodule Customers do
    use GoodBase.Search.Resource, schema: Customer
    import Ecto.Query
    field :name
    index(do: track(:explicit))
    filter(:status, :enum, values: [:active, :inactive])
    metadata(:status, :string)

    expose do
      api(only: [:search, :suggest, :resolve], metadata: [:status])
    end

    def path(row), do: "/customers/#{row.id}"
    def query(scope), do: from(c in Customer, where: c.account_id == ^scope.account.id)
  end

  defmodule Restricted do
    use GoodBase.Search.Resource, schema: Customer
    field :name
    field :status
    index(do: track(:explicit))

    profile :listing do
      fields([:name])
    end

    expose do
      api(true)
    end

    def query(scope), do: Customers.query(scope)
  end

  defmodule Guides do
    use GoodBase.Search.Resource, schema: Customer
    field :name
    field :status
    filter(:status, :enum, values: [:active, :inactive])

    index do
      track(:explicit)
      retrieval(true)
      retrieval_content(& &1.name)
      embeddings(true)
      external_embedding(true)
    end

    expose do
      api(only: [:retrieve, :similar])
    end

    def query(scope), do: Customers.query(scope)
    def path(row), do: "/guides/#{row.id}"
  end

  defmodule Projects do
    use GoodBase.Search.Resource, schema: Project
    import Ecto.Query
    field :name
    index(do: track(:explicit))
    filter(:status, :enum, values: [:active, :inactive])

    profile :typeahead do
      min_chars(3)
      limit(1)
    end

    expose do
      api(true)
    end

    def query(scope), do: from(p in Project, where: p.account_id == ^scope.account.id)
  end

  defmodule Cities do
    use GoodBase.Search.Resource, schema: Customer, name: :cities
    field :name
    filter(:status, :enum, values: [:active, :inactive])

    display do
      subtitle([:note, :body])
    end

    expose do
      api(only: [:suggest, :resolve])
    end

    def query(scope), do: Customers.query(scope)
  end

  defmodule Hidden do
    use GoodBase.Search.Resource, schema: Customer
    field :name
    def query(scope), do: Customers.query(scope)
  end

  defmodule Slow do
    use GoodBase.Search.Resource, schema: Customer
    field :name

    expose do
      api(true)
    end

    def query(scope) do
      if Application.get_env(:goodbase_search, :stall) do
        receive do
          :continue -> :ok
        end
      end

      Customers.query(scope)
    end
  end

  defmodule Products do
    use GoodBase.Search.Resource, schema: Customer, name: :products
    field(:name)
    filter(:id, :integer)
    filter(:status, :boolean)
    metadata(:price, :number, source: &price/1, nullable: true)
    metadata(:status, :string)
    metadata(:internal, :string, source: &internal/1)

    expose do
      api(only: [:search, :suggest], metadata: [:status, :price])
    end

    def price(_), do: nil
    def internal(_), do: "secret"
    def query(_), do: Customer
  end

  defmodule Provider do
    @behaviour Torus.Embedding
    def embedding_model(opts), do: opts[:model]

    def generate(terms, _) do
      send(self(), {:embed, terms})
      for _ <- terms, do: Pgvector.new([1.0, 0.0])
    end
  end

  setup do
    Repo.query!(
      "CREATE TEMP TABLE search_api_notes (id int PRIMARY KEY, customer_id int, body text)"
    )

    Repo.query!("INSERT INTO search_api_notes VALUES (1, 1, 'Founded in Montreal')")

    for table <- ["search_api_customers", "search_api_projects"] do
      Repo.query!(
        "CREATE TEMP TABLE #{table} (id int PRIMARY KEY, account_id uuid, name text, status text)"
      )
    end

    TestEnv.put_env_on_exit(:goodbase_search, :resources, [
      Customers,
      Projects,
      Cities,
      Hidden,
      Slow
    ])

    account = account_fixture()
    other = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :member)
    account_user_fixture(user_fixture(), other, :member)
    a = Ecto.UUID.dump!(account.id)
    b = Ecto.UUID.dump!(other.id)

    Repo.query!(
      """
      INSERT INTO search_api_customers VALUES
        (1, $1, 'Acme Corporation', 'active'), (2, $1, 'Acme Labs', 'inactive'),
        (3, $1, '😀Acme', 'active'), (4, $2, 'Acme Elsewhere', 'active')
      """,
      [a, b]
    )

    Repo.query!(
      "INSERT INTO search_api_projects VALUES (1, $1, 'Acme rollout', 'active'), (2, $1, 'Acme audit', 'active')",
      [a]
    )

    %{account: account, other: other, user: user}
  end

  defp member(ctx, scopes \\ ["api:read"]),
    do: {oauth_access_token_fixture(ctx.user, scopes: scopes), ctx.account.slug}

  defp api(conn, {token, slug}),
    do: conn |> api(token) |> put_req_header("x-goodbase-account", slug)

  defp api(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  defp post_json(conn, path, body), do: conn |> api_json() |> post(path, Jason.encode!(body))
  defp api_json(conn), do: put_req_header(conn, "content-type", "application/json")

  defp assert_schema(body, name),
    do: OpenApiSpex.TestAssertions.assert_schema(body, name, ApiSpec.spec())

  @tag vectors: System.get_env("SEARCH_VECTOR_TEST") == "1"
  test "similar and retrieval share the account's weighted limit before provider work", ctx do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Guides])

    if ctx.vectors do
      GoodBase.Search.index!(Guides, Repo.get!(Customer, 1), sync: true)

      TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{
        "api" => [provider: Provider, model: "test", dimensions: 2, cutoff: 0.5]
      })

      assert {:ok, _} = Vectors.stage("api")
      assert {:ok, _} = Vectors.reembed("api")
      assert {:ok, _} = Vectors.activate("api", evaluated: true)
      assert_received {:embed, ["Acme Corporation"]}
      assert_received {:embed, ["configuration check"]}
    end

    # Each endpoint alone would fit (1 and 1 + 10); together they cost 12.
    TestEnv.put_env_on_exit(:goodbase, GoodBase.RateLimit,
      enabled: true,
      buckets: [search_retrieval: [limit: 11, scale: 60_000]]
    )

    GoodBase.RateLimit.reset()
    on_exit(&GoodBase.RateLimit.reset/0)
    token = member(ctx)

    for action <- ["similar", "retrieve"] do
      body = %{resource: "guides", q: "acme"}
      request = if action == "retrieve", do: Map.put(body, :count_mode, "estimated"), else: body

      build_conn()
      |> api(token)
      |> post_json("/api/v1/search/" <> action, request)
      |> json_response(200)
    end

    semantic = fn ->
      build_conn()
      |> api(token)
      |> post_json("/api/v1/search/retrieve", %{
        resource: "guides",
        q: "acme",
        strategy: "semantic",
        count_mode: "estimated"
      })
    end

    conn = semantic.()
    assert [_] = get_resp_header(conn, "retry-after")
    assert json_response(conn, 429)
    refute_received {:embed, _}

    if ctx.vectors do
      GoodBase.RateLimit.reset()

      build_conn()
      |> api(token)
      |> post_json("/api/v1/search/retrieve", %{
        resource: "guides",
        q: "acme",
        count_mode: "estimated"
      })
      |> json_response(200)

      assert %{"data" => [%{"source_id" => "1"}]} = json_response(semantic.(), 200)
      assert_received {:embed, ["acme"]}
    end
  end

  test "retrieval requires a separate grant and never returns human-only fields or another account",
       ctx do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Guides, Projects])
    for row <- Repo.all(Customer), do: GoodBase.Search.index!(Guides, row, sync: true)
    token = member(ctx)

    post = fn action, body, status ->
      build_conn()
      |> api(token)
      |> post_json("/api/v1/search/" <> action, body)
      |> json_response(status)
    end

    request = %{
      resource: "guides",
      q: "acme",
      count_mode: "estimated",
      filters: %{status: "active"}
    }

    body = post.("retrieve", request, 200)
    assert_schema(body, "RetrievalResponse")
    assert Enum.sort(Enum.map(body["data"], & &1["path"])) == ["/guides/1", "/guides/3"]
    refute body["context"] =~ "active"
    assert body["token_count_estimated"]
    post.("retrieve", %{request | resource: "projects"}, 404)
    post.("retrieve", %{request | filters: %{status: %{gt: "a"}}}, 422)
    post.("retrieve", %{request | count_mode: "exact"}, 503)

    post.(
      "retrieve",
      Map.merge(request, %{limit: 30, max_tokens: 16_000, q: " " <> String.duplicate("😀", 8000)}),
      200
    )

    for extra <- [%{limit: 31}, %{max_tokens: 16_001}, %{q: String.duplicate("😀", 8001)}],
        do: post.("retrieve", Map.merge(request, extra), 422)

    similar = %{resource: "guides", source_id: "1", limit: 25}
    related = post.("similar", similar, 200)
    assert_schema(related, "RetrievalResponse")
    assert Enum.sort(Enum.map(related["data"], & &1["source_id"])) == ["2", "3"]
    refute Enum.any?(related["data"], &Map.has_key?(&1, "content"))
    post.("similar", %{similar | source_id: "4"}, 404)
    post.("similar", %{similar | limit: 26}, 422)

    for action <- ["similar", "retrieve"] do
      build_conn()
      |> api(member(ctx, ["api:write"]))
      |> post_json("/api/v1/search/" <> action, request)
      |> json_response(403)
    end
  end

  test "discovery lists only exposed operations, public filters and effective limits",
       %{conn: conn} = ctx do
    body = conn |> api(member(ctx)) |> get("/api/v1/search/resources") |> json_response(200)
    assert_schema(body, "ResourceListResponse")
    assert Enum.map(body["data"], & &1["name"]) == ~w(customers projects cities slow)
    [customers, _projects, cities, _slow] = body["data"]
    assert customers["operations"] == ~w(search suggest resolve)
    assert cities["operations"] == ~w(suggest resolve)

    assert customers["filters"] == %{
             "status" => %{
               "type" => "enum",
               "values" => ~w(active inactive),
               "operators" => ["eq"]
             }
           }

    assert customers["metadata"] == %{"status" => %{"type" => "string", "nullable" => false}}
    assert cities["metadata"] == %{}
    refute inspect(body) =~ "Elixir."

    assert body["limits"] == %{
             "suggest_default" => 8,
             "suggest_max" => 25,
             "search_default" => 20,
             "search_max" => 100,
             "resolve_max" => 100,
             "term_max" => 500
           }
  end

  test "grouped search shares the limit, describes groups and continues one group",
       %{conn: conn} = ctx do
    token = member(ctx)
    request = %{q: "acme", resources: ["customers", "projects"], limit: 3}
    body = conn |> api(token) |> post_json("/api/v1/search", request) |> json_response(200)
    assert_schema(body, "SearchResponse")

    assert Enum.map(body["data"], &{&1["resource"], &1["id"]}) ==
             [{"customers", "1"}, {"customers", "2"}, {"projects", "1"}]

    assert [%{"resource" => "customers", "status" => "ok", "next_after" => cursor}, projects] =
             body["groups"]

    assert %{"label" => "Projects", "next_after" => projects_cursor} = projects
    assert is_binary(projects_cursor)
    assert body["partial"] == false and body["warnings"] == []
    assert hd(body["data"])["metadata"] == %{"status" => "active"}
    assert hd(body["data"])["path"] == "/customers/1"

    more =
      build_conn()
      |> api(token)
      |> post_json("/api/v1/search", Map.merge(request, %{group: "customers", after: cursor}))
      |> json_response(200)

    assert [%{"id" => "3"}] = more["data"]
    assert [%{"resource" => "customers", "next_after" => nil}] = more["groups"]

    for altered <- [%{q: "acm"}, %{filters: %{status: "active"}}, %{group: "projects"}] do
      body = Map.merge(request, %{group: "customers", after: cursor}) |> Map.merge(altered)

      assert %{"errors" => _} =
               build_conn()
               |> api(token)
               |> post_json("/api/v1/search", body)
               |> json_response(422)
    end
  end

  test "a single resource is flat, account-scoped and continues with next_after",
       %{conn: conn} = ctx do
    token = member(ctx)
    request = %{q: "acme", resource: "customers", limit: 2, filters: %{status: "active"}}
    body = conn |> api(token) |> post_json("/api/v1/search", request) |> json_response(200)
    assert_schema(body, "SearchResponse")
    refute Map.has_key?(body, "groups")
    assert Enum.map(body["data"], & &1["id"]) == ["1", "3"]
    assert body["next_after"] == nil

    page =
      build_conn()
      |> api(token)
      |> post_json("/api/v1/search", %{q: "acme", resource: "customers", limit: 1})
      |> json_response(200)

    assert [%{"id" => "1"}] = page["data"]

    next =
      build_conn()
      |> api(token)
      |> post_json("/api/v1/search", %{
        q: "acme",
        resource: "customers",
        limit: 1,
        after: page["next_after"]
      })
      |> json_response(200)

    assert [%{"id" => "2"}] = next["data"]
  end

  test "highlights are half-open UTF-16 ranges", %{conn: conn} = ctx do
    body =
      conn
      |> api(member(ctx))
      |> post_json("/api/v1/search/suggest", %{resource: "customers", q: "acme"})
      |> json_response(200)

    assert_schema(body, "ResultListResponse")
    emoji = Enum.find(body["data"], &(&1["id"] == "3"))
    assert emoji["title"] == "😀Acme"
    assert emoji["highlights"] == %{"title" => [%{"start" => 2, "end" => 6}]}
  end

  test "suggest and resolve honour picker exposure, filters and order", %{conn: conn} = ctx do
    token = member(ctx)
    picker = %{resource: "cities", profile: "typeahead", filters: %{status: "active"}}

    suggestions =
      conn
      |> api(token)
      |> post_json("/api/v1/search/suggest", Map.put(picker, :q, "acm"))
      |> json_response(200)

    assert Enum.map(suggestions["data"], & &1["id"]) == ["1", "3"]

    resolved =
      build_conn()
      |> api(token)
      |> post_json("/api/v1/search/resolve", Map.put(picker, :ids, ["3", "2", "4", "999", "1"]))
      |> json_response(200)

    assert Enum.map(resolved["data"], & &1["id"]) == ["3", "1"]

    for {path, body} <- [
          {"/api/v1/search", %{q: "acme", resource: "cities"}},
          {"/api/v1/search/suggest", %{q: "acme", resource: "hidden"}},
          {"/api/v1/search/resolve", %{ids: ["1"], resource: "customerz"}}
        ] do
      assert build_conn() |> api(token) |> post_json(path, body) |> json_response(404)
    end

    for body <- [
          Map.merge(picker, %{q: "acm", profile: "typo"}),
          Map.merge(picker, %{q: "acm", filters: %{status: "missing"}}),
          Map.merge(picker, %{q: "acm", filters: %{country: "us"}}),
          Map.merge(picker, %{q: "acm", limit: 26})
        ] do
      assert build_conn()
             |> api(token)
             |> post_json("/api/v1/search/suggest", body)
             |> json_response(422)
    end

    for ids <- [Enum.map(1..101, &to_string/1), [1], "1"] do
      assert build_conn()
             |> api(token)
             |> post_json("/api/v1/search/resolve", Map.put(picker, :ids, ids))
             |> json_response(422)
    end
  end

  test "indexed search rejects a narrowed listing even when the profile is implicit", ctx do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Restricted])
    token = member(ctx)
    request = %{q: "active", resource: "restricted", mode: "indexed"}

    for body <- [request, Map.put(request, :profile, "listing")] do
      assert %{"errors" => %{"profile" => _}} =
               build_conn()
               |> api(token)
               |> post_json("/api/v1/search", body)
               |> json_response(422)
    end
  end

  test "indexed profiles enforce minimums and per-resource caps without skipping hits", ctx do
    token = member(ctx)
    projects = [Repo.get!(Project, 1), Repo.get!(Project, 2)]
    assert {:ok, _} = GoodBase.Search.index_many(Projects, projects, sync: true)
    assert {:ok, _} = GoodBase.Search.index(Customers, Repo.get!(Customer, 1), sync: true)

    search = fn opts, status ->
      body = Map.merge(%{q: "acm", mode: "indexed", profile: "typeahead"}, opts)
      build_conn() |> api(token) |> post_json("/api/v1/search", body) |> json_response(status)
    end

    assert %{"data" => [], "next_after" => nil} = search.(%{resource: "projects", q: " ac "}, 200)
    assert %{"errors" => %{"limit" => _}} = search.(%{resource: "projects", limit: 2}, 422)
    assert %{"data" => [_], "next_after" => cursor} = search.(%{resource: "projects"}, 200)
    assert is_binary(cursor)

    both = %{resources: ["customers", "projects"], limit: 3}
    assert %{"data" => [%{"resource" => "customers"}]} = search.(Map.put(both, :q, "ac"), 200)
    assert %{"data" => first, "next_after" => cursor} = search.(both, 200)
    assert Enum.count(first, &(&1["resource"] == "projects")) == 1
    assert is_binary(cursor)
    assert %{"data" => rest, "next_after" => nil} = search.(Map.put(both, :after, cursor), 200)

    assert Enum.sort(Enum.map(first ++ rest, &{&1["resource"], &1["id"]})) ==
             [{"customers", "1"}, {"projects", "1"}, {"projects", "2"}]
  end

  test "indexed results share one cursor and the configured budget across resources", ctx do
    token = member(ctx)
    TestEnv.put_env_on_exit(:goodbase_search, :limits, search_default: 1, search_max: 2)

    for {resource, row} <- [
          {Customers, Repo.get!(Customer, 1)},
          {Projects, Repo.get!(Project, 1)}
        ] do
      assert {:ok, _} = GoodBase.Search.index(resource, row, sync: true)
    end

    request = %{q: "acme", resources: ["customers", "projects"], mode: "indexed"}

    search = fn opts, status ->
      build_conn()
      |> api(token)
      |> post_json("/api/v1/search", Map.merge(request, opts))
      |> json_response(status)
    end

    first = search.(%{}, 200)
    assert_schema(first, "SearchResponse")
    refute Map.has_key?(first, "groups")
    assert %{"data" => [a], "next_after" => cursor} = first
    assert is_binary(cursor)
    assert %{"data" => [b], "next_after" => nil} = search.(%{after: cursor}, 200)
    assert Enum.sort([a["resource"], b["resource"]]) == ["customers", "projects"]

    for opts <- [
          %{group: "projects", after: cursor},
          %{per_group: 1},
          %{group_by: "resource"},
          %{limit: 3}
        ] do
      assert %{"errors" => _} = search.(opts, 422)
    end
  end

  test "requests are validated whole and direct-only targets cannot be indexed",
       %{conn: conn} = ctx do
    token = member(ctx)

    for body <- [
          %{q: "acme", resources: ["customers", "slow"], mode: "indexed"},
          %{q: "acme", resources: ["customers", "projects"], filters: %{nope: "x"}},
          %{q: "acme", resource: "customers", resources: ["projects"]},
          %{q: "acme", resource: "customers", limit: 101},
          %{q: String.duplicate("😀", 501), resource: "customers"},
          %{q: "acme", resource: "customers", after: "garbage"},
          %{q: 42, resource: "customers"}
        ] do
      assert %{"errors" => _} =
               conn |> api(token) |> post_json("/api/v1/search", body) |> json_response(422)
    end

    assert conn
           |> api(token)
           |> post_json("/api/v1/search", %{q: String.duplicate("😀", 500), resource: "customers"})
           |> json_response(200)
  end

  test "a failed group is partial with a retry cursor; a failed single resource is 503",
       %{conn: conn} = ctx do
    token = member(ctx)
    TestEnv.put_env_on_exit(:goodbase_search, :timeout, 300)
    TestEnv.put_env_on_exit(:goodbase_search, :stall, true)
    request = %{q: "acme", resources: ["slow", "projects"]}
    body = conn |> api(token) |> post_json("/api/v1/search", request) |> json_response(200)
    assert_schema(body, "SearchResponse")

    assert body["partial"] and
             body["warnings"] == [%{"resource" => "slow", "reason" => "timeout"}]

    assert [%{"status" => "failed", "retry_after" => retry}, %{"status" => "ok"}] = body["groups"]
    assert Enum.all?(body["data"], &(&1["resource"] == "projects"))

    assert %{"errors" => %{"detail" => _}} =
             build_conn()
             |> api(token)
             |> post_json("/api/v1/search", %{q: "acme", resource: "slow"})
             |> json_response(503)

    Application.put_env(:goodbase_search, :stall, false)

    retried =
      build_conn()
      |> api(token)
      |> post_json("/api/v1/search", Map.merge(request, %{group: "slow", after: retry}))
      |> json_response(200)

    assert Enum.map(retried["data"], & &1["id"]) == ["1", "2", "3"]
  end

  @tag :oauth
  test "credentials need api:read, and OAuth selects the account by header",
       %{conn: conn} = ctx do
    assert conn
           |> put_req_header("accept", "application/json")
           |> get("/api/v1/search/resources")
           |> json_response(401)

    denied =
      build_conn() |> api(member(ctx, ["api:write"])) |> post_json("/api/v1/search", %{q: "acme"})

    assert json_response(denied, 403)

    assert get_resp_header(denied, "www-authenticate") == [
             ~s|Bearer error="insufficient_scope", scope="api:read"|
           ]

    # Search names no permission, so it refuses service accounts.
    service = service_account_api_key_fixture(ctx.account, permissions: ["files:view"])
    assert build_conn() |> api(service) |> get("/api/v1/search/resources") |> json_response(403)

    for action <- ["", "/suggest", "/resolve", "/retrieve", "/similar"] do
      conn = build_conn() |> api(service) |> post_json("/api/v1/search" <> action, %{q: "acme"})
      assert json_response(conn, 403)
    end

    :ok = Provisioning.provision()
    token = OauthFlow.api_access_token(ctx.user)
    request = %{q: "acme", resource: "customers"}

    assert build_conn()
           |> api(token)
           |> post_json("/api/v1/search", request)
           |> json_response(400)

    own =
      build_conn()
      |> api(token)
      |> put_req_header("x-goodbase-account", ctx.account.slug)
      |> post_json("/api/v1/search", request)
      |> json_response(200)

    assert Enum.map(own["data"], & &1["id"]) == ["1", "2", "3"]

    assert build_conn()
           |> api(token)
           |> put_req_header("x-goodbase-account", ctx.other.slug)
           |> post_json("/api/v1/search", request)
           |> json_response(404)
  end

  test "terms and IDs stay out of debug logs while other API routers keep theirs",
       %{conn: conn} = ctx do
    TestEnv.put_env_on_exit(:goodbase_web, :api_router, UserAppWeb.ApiRouter)

    admin_user = user_fixture()
    account_user_fixture(admin_user, ctx.account, :admin)
    admin = member(%{ctx | user: admin_user})

    token = member(ctx)
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log([level: :debug], fn ->
        conn
        |> api(token)
        |> post_json("/api/v1/search", %{q: "zebrasecret", resource: "customers"})
        |> json_response(200)

        resolved =
          build_conn()
          |> api(token)
          |> post_json("/api/v1/search/resolve", %{resource: "cities", ids: ["1", "424242"]})
          |> json_response(200)

        assert [%{"id" => "1", "subtitle" => "Founded in Montreal"}] = resolved["data"]

        build_conn()
        |> api(admin)
        |> get("/api/v1/widgets?probe=controlvalue")
        |> json_response(200)
      end)

    assert log =~ "POST /api/v1/search/resolve"
    assert log =~ "Processing with UserAppWeb.Api.WidgetController.index/2"
    assert log =~ "controlvalue"
    refute log =~ "Processing with GoodBaseWeb.ApiRouter"
    refute log =~ "zebrasecret"
    refute log =~ "424242"
  end

  test "configured limits bound requests, grouped totals, Unicode terms and discovery",
       %{conn: conn} = ctx do
    TestEnv.put_env_on_exit(:goodbase_search, :limits,
      suggest_default: 1,
      suggest_max: 2,
      search_default: 2,
      search_max: 3,
      resolve_max: 2,
      term_max: 4
    )

    token = member(ctx)
    limits = conn |> api(token) |> get("/api/v1/search/resources") |> json_response(200)
    assert limits["limits"]["resolve_max"] == 2

    post = fn path, body -> build_conn() |> api(token) |> post_json(path, body) end
    grouped = %{q: "acme", resources: ["customers", "projects"]}
    assert length(json_response(post.("/api/v1/search", grouped), 200)["data"]) == 2

    assert length(
             json_response(post.("/api/v1/search", Map.put(grouped, :limit, 3)), 200)["data"]
           ) == 3

    assert json_response(post.("/api/v1/search", Map.put(grouped, :limit, 4)), 422)
    assert json_response(post.("/api/v1/search", Map.put(grouped, :per_group, 4)), 422)

    suggest = %{q: "acme", resource: "customers"}
    assert [_] = json_response(post.("/api/v1/search/suggest", suggest), 200)["data"]

    assert [_, _] =
             json_response(post.("/api/v1/search/suggest", Map.put(suggest, :limit, 2)), 200)[
               "data"
             ]

    assert json_response(post.("/api/v1/search/suggest", Map.put(suggest, :limit, 3)), 422)

    assert json_response(post.("/api/v1/search", %{q: "😀e\u0301a", resource: "customers"}), 200)
    assert json_response(post.("/api/v1/search", %{q: "😀e\u0301ab", resource: "customers"}), 422)

    resolve = %{resource: "cities"}

    assert [_, _] =
             json_response(
               post.("/api/v1/search/resolve", Map.put(resolve, :ids, ["1", "2"])),
               200
             )["data"]

    assert json_response(
             post.("/api/v1/search/resolve", Map.put(resolve, :ids, ["1", "2", "3"])),
             422
           )
  end

  test "limit overrides are validated" do
    for limits <- [
          [suggest_max: 0],
          [nope: 1],
          [search_default: 5, search_max: 4],
          [term_max: "9"]
        ] do
      TestEnv.put_env_on_exit(:goodbase_search, :limits, limits)
      assert_raise ArgumentError, fn -> Limits.all() end
    end

    TestEnv.put_env_on_exit(:goodbase_search, :limits, resolve_max: 7)
    assert Limits.get(:resolve_max) == 7
    assert Limits.get(:suggest_default) == 8
  end

  test "the spec classifies search routes as upstream with read access" do
    paths = fn scope -> Map.keys(ApiSpec.spec(scope).paths) end

    search =
      ~w(/api/v1/search /api/v1/search/resolve /api/v1/search/resources /api/v1/search/suggest)

    assert search -- paths.(:upstream) == []
    assert search -- paths.(:all) == []
    assert Enum.filter(paths.(:app), &String.starts_with?(&1, "/api/v1/search")) == []

    operation = ApiSpec.spec(:all).paths["/api/v1/search"].post
    assert operation.extensions["x-access"] == %{"scope" => "api:read", "permission" => nil}
    assert Enum.any?(operation.parameters, &(&1.name == :"X-Goodbase-Account"))
    assert GoodBaseWeb.ApiAccess.validate_routes() == :ok
  end

  @tag :tmp_dir
  test "types exposed resources from declarations and drops removed ones", %{tmp_dir: dir} do
    path = Path.join(dir, "search.gen.ts")
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Customers, Cities, Hidden, Products])
    Types.run([path])
    source = File.read!(path)
    fixture = Path.expand("../../../../../packages/react/type-tests/search.gen.ts", __DIR__)
    assert source == File.read!(fixture)

    Types.run([path])
    assert File.read!(path) == source

    Application.put_env(:goodbase_search, :resources, [Customers, Hidden])
    Types.run([path])
    refute File.read!(path) =~ "cities"

    Application.put_env(:goodbase_search, :resources, [Hidden])
    Types.run([path])
    refute File.exists?(path)
  end
end
