defmodule GoodBase.SearchTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Search
  alias GoodBase.TestEnv

  defmodule Note do
    use Ecto.Schema

    schema "search_test_notes" do
      field :customer_id, :integer
      field :body, :string
    end
  end

  defmodule Customer do
    use Ecto.Schema

    schema "search_test_customers" do
      field :account_id, :integer
      field :name, :string
      field :status, :string
      has_many :notes, Note
      has_one :featured_note, Note, where: [id: 1]
    end
  end

  defmodule Tag do
    use Ecto.Schema
    @primary_key {:id, :binary_id, autogenerate: true}
    schema "search_test_tags" do
      field :name, :string
    end
  end

  defmodule Tags do
    use GoodBase.Search.Resource, schema: Tag
    field :name
    def query(_), do: Tag
  end

  defmodule People do
    use GoodBase.Search.Resource, schema: Customer
    field :name

    def query({account, variant}) do
      scoped = from c in Customer, where: c.account_id == ^account
      joined = from c in scoped, left_join: n in assoc(c, :notes)

      case variant do
        :distinct_on -> distinct(joined, [c], c.id)
        :distinct -> joined |> distinct(true) |> order_by(:name)
        :full -> select(scoped, [c], c)
        :partial -> select(scoped, [c], struct(c, [:id]))
      end
    end
  end

  defmodule Customers do
    use GoodBase.Search.Resource, schema: Customer
    field :name
    field :note, source: [:notes, :body]
    filter(:status, :enum, values: [:active, :inactive])
    def query(account), do: from(c in Customer, where: c.account_id == ^account)
  end

  defmodule Picker do
    use GoodBase.Search.Resource, schema: Customer, name: :people, label: "People"
    field :name
    field :note, source: [:notes, :body]
    field :featured, source: [:featured_note, :body]
    filter(:status, :enum, values: [:active, :inactive])
    metadata(:price, :number, source: &price/1, nullable: true)
    metadata(:status, :string)

    profile :typeahead do
      fields([:name])
      limit(1)
    end

    display do
      title(&full_name/1)
      subtitle(:featured)
      badge(:status)
    end

    expose do
      api(only: [:suggest, :resolve], metadata: [:price])
      global_search(true)
    end

    defp price(%{id: 1}), do: 1.5
    defp price(_), do: nil
    defp full_name(row), do: "😀#{row.name} #{row.name}"
    def path(row), do: "/people/#{row.id}"
    def available?(scope, _operation), do: scope != 2
    def query(account), do: Customers.query(account)
  end

  defmodule Names do
    use GoodBase.Search.Resource, schema: Customer
    field :name
    def query(account), do: Customers.query(account)
  end

  defmodule Active do
    use GoodBase.Search.Resource, schema: Customer
    field :name

    expose do
      command_palette(true)
    end

    def query(account), do: from(c in Customers.query(account), where: c.status == "active")
  end

  defmodule Slow do
    use GoodBase.Search.Resource, schema: Customer
    field :name

    def query(account) do
      if Application.get_env(:goodbase_search, :stall) do
        receive do
          :continue -> :ok
        end
      end

      Customers.query(account)
    end
  end

  setup do
    Repo.query!(
      "CREATE TEMP TABLE search_test_customers (id int PRIMARY KEY, account_id int, name text, status text)"
    )

    Repo.query!(
      "CREATE TEMP TABLE search_test_notes (id int PRIMARY KEY, customer_id int, body text)"
    )

    Repo.query!("""
    INSERT INTO search_test_customers VALUES
      (1, 1, 'Acme', 'active'), (2, 1, 'Working with Acme', 'inactive'),
      (3, 1, 'Northacme', 'active'), (4, 1, NULL, 'active'),
      (5, 2, 'Acme', 'active'), (6, 1, '50%_off', 'active'), (7, 1, 'Acne', 'active')
    """)

    Repo.query!(
      "INSERT INTO search_test_notes VALUES (1,4,'Acme'), (2,4,'Acme again'), (3,5,'Acme')"
    )

    :ok
  end

  test "runtime fields and resource listings preserve scope, projection and caller ordering" do
    listing = from(c in Customers.query(1), select: c.id, order_by: [desc: c.id], limit: 2)
    assert [2, 1] == Repo.all(Search.filter(listing, "  acm ", [:name]))
    assert [4, 2] == Repo.all(Search.filter(listing, "acm", Customers))
    assert [1, 2, 4] == ids(Search.query(1, Customers, "acm"))
    assert [5] == ids(Search.query(2, Customers, "a"))
    assert [1, 2, 3, 4, 6, 7] == ids(Search.query(1, Customers, "  "))
    assert [] == ids(Search.query(1, Customers, "!!!"))
    assert_raise ArgumentError, fn -> Search.filter(Customer, "acm", [:name]) end
  end

  test "strategies preserve literal wildcards, named expressions and fuzzy alternatives" do
    q = Customers.query(1)
    assert [1] == ids(Search.filter(q, "ACME", name: [match: :exact]))
    assert [1] == ids(Search.filter(q, "acm", name: [match: :prefix]))
    assert [1, 2, 3] == ids(Search.filter(q, "acme", name: [match: :contains]))
    assert [6] == ids(Search.filter(q, "%_", name: [match: :contains]))
    assert [1, 2, 3, 7] == ids(Search.filter(q, "acme", name: [fuzzy: true]))
    named = from c in q, as: :customer
    expression = fn -> dynamic([customer: c], fragment("upper(?)", c.name)) end
    assert [1, 2] == ids(Search.filter(named, "acm", label: [source: expression]))
  end

  test "typed filters survive blank terms and invalid input never broadens a listing" do
    assert {:ok, input} = Search.normalize(Customers, nil, filters: %{"status" => "inactive"})
    assert [2] == ids(Search.query(1, Customers, input))
    assert {:ok, input} = Search.normalize(Customers, "acm", filters: %{status: :active})
    assert [1, 4] == ids(Search.query(1, Customers, input))

    for params <- [
          nil,
          %{"unknown" => true},
          %{status: "missing"},
          %{status: nil},
          %{"status" => "inactive", status: :active}
        ] do
      assert {:error, {:validation, _}} = Search.normalize(Customers, "", filters: params)
    end
  end

  test "opt-in relevance ranks match strength, weight and primary key independently of row order" do
    Repo.query!("""
    INSERT INTO search_test_customers VALUES
      (8, 1, 'Acme Corporation', 'active'), (9, 1, 'Other', 'ACME')
    """)

    fields = [
      status: [match: :exact, weight: :highest],
      name: [match: :contains, weight: :high, fuzzy: true]
    ]

    listing = Search.filter(Customers.query(1), "acme", fields)
    assert [9, 1, 8, 2, 3, 7] == ranked_ids(Search.order_by_relevance(listing, "acme", fields))
    assert [1, 2, 3, 7, 8, 9] == ids(listing)
    related = Search.query(1, Customers, "acme")
    assert [1, 4, 8, 2] == ranked_ids(Search.order_by_relevance(related, "acme", Customers))

    for {stronger, weaker} <- [high: :normal, normal: :low] do
      pair = [status: [match: :exact, weight: stronger], name: [match: :exact, weight: weaker]]
      matches = Search.filter(Customers.query(1), "acme", pair)
      assert [9, 1] == ranked_ids(Search.order_by_relevance(matches, "acme", pair))
    end

    Repo.query!(
      "INSERT INTO search_test_customers VALUES (12,1,'Tie','active'),(11,1,'Tie','active')"
    )

    tied = Search.query(1, Names, "tie") |> Search.order_by_relevance("tie", Names)
    assert [11, 12] == ranked_ids(order_by(tied, desc: :id))
  end

  test "length counts trimmed Unicode scalar values" do
    term = String.duplicate("界😀e\u0301", 125)
    assert {:ok, %{term: ^term}} = Search.normalize(Customers, " #{term} ")
    assert [] == Search.search!(1, term, resource: Names).results

    for bad <- [term <> "a", <<255>>, "a\0", 123] do
      assert {:error, {:validation, _}} = Search.normalize(Customers, bad)
      assert {:error, {:validation, _}} = Search.search(1, bad, resource: Names)
      assert_raise ArgumentError, fn -> Search.query(1, Customers, bad) end
    end
  end

  test "discovery distinguishes empty and unavailable, global and picker-only exposure" do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Customers, Picker])

    assert [%{name: :people, operations: [:suggest, :resolve], metadata: metadata}] =
             Search.resources(9, :api)

    assert metadata == %{price: %{type: :number, nullable: true}}
    assert [] == Search.resources(2, :api)
    assert {:error, :unavailable} = Search.search(1, "acme", resource: Picker, consumer: :api)
    assert {:error, :unavailable} = Search.resolve(2, Picker, 5)
    assert [%{resource: :people, metadata: data} | _] = Search.search!(1, "acme").results
    assert data == %{}
    assert [] == Search.search!(2, "acme").results
    assert [] == Search.search!(9, "acme").results
    assert [] == Search.search!(1, "  ").results
  end

  test "suggestions narrow matching fields and return only approved presentation data" do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Picker])
    opts = [resource: Picker, consumer: :api]
    assert [] == Search.suggest!(1, "a", opts).results
    assert [] == Search.suggest!(1, "again", opts).results
    assert [hit] = Search.suggest!(1, "acme", opts).results
    assert hit.id == "1" and hit.path == "/people/1"
    assert hit.title == "😀Acme Acme" and hit.badge == "active"
    assert hit.highlights.title == [%{start: 4, end: 8}, %{start: 9, end: 13}]
    assert hit.metadata == %{price: 1.5}
    assert [note] = Search.search!(1, "again", resource: Picker).results
    assert note.subtitle == "Acme"
    filtered = [consumer: :api, filters: %{status: :inactive}]
    assert [%{id: "2"}] = Search.suggest!(1, "acme", [resource: Picker] ++ filtered).results
    assert [%{id: "2"}] = Search.resolve!(1, Picker, [1, 2], filtered).results
    assert {:error, {:validation, _}} = Search.suggest(1, "acme", [profile: :typo] ++ opts)
  end

  test "resolve ignores suggestion caps, preserves input order and reapplies filters" do
    opts = [filters: %{"status" => "active"}, profile: "typeahead"]
    hits = Search.resolve!(1, Picker, ["7", 2, 5, 99, 1, 7], opts).results
    assert Enum.map(hits, & &1.id) == ["7", "1", "7"]
    assert hd(hits).metadata.price == nil
    assert [] == Search.resolve!(1, Picker, 1, filters: %{status: :inactive}).results
    assert {:error, {:validation, _}} = Search.resolve(1, Picker, ["bad"])
    assert {:error, {:validation, _}} = Search.resolve(1, Picker, Enum.to_list(1..101))
    assert {:ok, _} = Search.resolve(1, Picker, Enum.to_list(1..100))
  end

  test "resolve canonicalizes UUIDs before restoring order and rejects malformed text" do
    Repo.query!("CREATE TEMP TABLE search_test_tags (id uuid PRIMARY KEY, name text)")
    id = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa"
    Repo.insert!(%Tag{id: id, name: "Acme"})
    assert [%{id: ^id}, %{id: ^id}] = Search.resolve!(1, Tags, [String.upcase(id), id]).results

    for bad <- ["bad", "warehouse worker", 123, nil] do
      assert {:error, {:validation, %{ids: :invalid}}} = Search.resolve(1, Tags, [bad])
    end
  end

  for variant <- [:distinct_on, :distinct, :full] do
    test "#{variant} returns each ranked record once and supports resolution" do
      scope = {1, unquote(variant)}
      Repo.query!("UPDATE search_test_customers SET name = 'Acme' WHERE id = 4")
      Repo.query!("UPDATE search_test_customers SET name = 'Other' WHERE id = 1")
      opts = [resource: People, limit: 1]
      assert %{results: [%{id: "4"}], next_after: cursor} = Search.search!(scope, "acme", opts)
      assert is_binary(cursor)

      assert %{results: [%{id: "2"}], next_after: nil} =
               Search.search!(scope, "acme", [after: cursor] ++ opts)

      assert [%{id: "4"}] = Search.suggest!(scope, "acme", opts).results
      assert [%{id: "4"}] = Search.resolve!(scope, People, [5, 4]).results
    end
  end

  test "partial projections remain invalid" do
    assert {:error, :resource_failed} = Search.search({1, :partial}, "acme", resource: People)

    assert {:error, :resource_failed} =
             Repo.transact(fn -> Search.resolve({1, :partial}, People, 1) end)
  end

  test "executed operations use the caller's transaction" do
    assert {:ok, :checked} =
             Repo.transact(fn ->
               Repo.insert!(%Customer{id: 20, account_id: 1, name: "Pending"})
               assert [%{id: "20"}] = Search.search!(1, "pending", resource: Names).results
               assert [%{id: "20"}] = Search.suggest!(1, "pending", resource: Names).results
               assert [%{id: "20"}] = Search.resolve!(1, Names, 20).results
               {:ok, :checked}
             end)
  end

  test "a single continuation handles ties and reads current scope on every page" do
    opts = [resource: Customers, limit: 1]
    page = Search.search!(1, "acme", opts)
    assert [%{id: "1"}] = page.results
    more = [after: page.next_after] ++ opts
    assert [%{id: "4"}] = Search.search!(1, "acme", more).results
    Repo.query!("UPDATE search_test_customers SET account_id=2 WHERE id=4")
    assert %{results: [%{id: "2"}], next_after: nil} = Search.search!(1, "acme", more)
    assert {:error, :invalid_cursor} = Search.search(2, "acme", more)
    assert {:error, :invalid_cursor} = Search.search(1, "acm", more)

    assert {:error, :invalid_cursor} =
             Search.search(1, "acme", [filters: %{status: :active}] ++ more)

    assert {:error, :invalid_cursor} = Search.search(1, "acme", [after: "garbage"] ++ opts)
  end

  test "groups share the budget and resume independently even from a zero allocation" do
    opts = [resources: [Customers, Names, Picker], limit: 2]
    page = Search.search!(1, "acme", opts)
    assert Enum.map(page.results, & &1.resource) == [:customers, :names]
    assert [customers, names, people] = page.groups
    assert page.next_after == nil

    for {group, ids} <- [{customers, ["4", "2"]}, {names, ["2"]}, {people, ["1", "4"]}] do
      more = Search.search!(1, "acme", [group: group.resource, after: group.next_after] ++ opts)
      assert Enum.map(more.results, & &1.id) == ids
    end

    assert {:error, :invalid_cursor} =
             Search.search(1, "acme", [group: :names, after: people.next_after] ++ opts)

    assert {:error, {:validation, _}} =
             Search.search(1, "acme", [filters: %{status: :active}] ++ opts)

    assert {:error, {:validation, _}} = Search.search(1, "acme", [mode: :indexed] ++ opts)
  end

  test "uneven groups redistribute unused slots and traverse tied hits to exhaustion" do
    Repo.query!("""
    INSERT INTO search_test_customers
    SELECT i, 1, 'Tied', CASE WHEN i=10 THEN 'active' ELSE 'inactive' END
    FROM generate_series(10, 14) i
    """)

    opts = [resources: [Active, Names, Customers], limit: 5, per_group: 2]
    page = Search.search!(1, "tie", opts)

    assert Enum.frequencies_by(page.results, & &1.resource) == %{
             active: 1,
             names: 2,
             customers: 2
           }

    assert [%{next_after: nil} | groups] = page.groups

    for group <- groups do
      more = fn cursor ->
        Search.search!(1, "tie", [group: group.resource, after: cursor] ++ opts)
      end

      second = more.(group.next_after)
      third = more.(hd(second.groups).next_after)
      assert [%{next_after: nil}] = third.groups
      first = Enum.filter(page.results, &(&1.resource == group.resource))
      assert Enum.map(first ++ second.results ++ third.results, & &1.id) == ~w(10 11 12 13 14)
    end
  end

  test "a failed group has a retry cursor, not an exhaustion signal" do
    TestEnv.put_env_on_exit(:goodbase_search, :timeout, 500)
    TestEnv.put_env_on_exit(:goodbase_search, :stall, true)
    opts = [resources: [Slow, Names]]
    assert {:error, :timeout} = Search.search(1, "acme", resource: Slow)
    page = Search.search!(1, "acme", opts)
    assert page.partial? and length(page.results) == 2
    assert [%{resource: :slow, reason: :timeout}] = page.warnings
    assert [%{status: :failed, retry_after: retry}, %{status: :ok, next_after: nil}] = page.groups
    Application.put_env(:goodbase_search, :stall, false)

    assert [%{id: "1"}, %{id: "2"}] =
             Search.search!(1, "acme", [group: :slow, after: retry] ++ opts).results
  end

  test "retrying a later timeout resumes after the last emitted hit" do
    TestEnv.put_env_on_exit(:goodbase_search, :timeout, 500)
    opts = [resources: [Slow, Names], limit: 2]
    page = Search.search!(1, "acme", opts)
    assert [%{resource: :slow, id: "1"}, _] = page.results
    more = fn cursor -> Search.search!(1, "acme", [group: :slow, after: cursor] ++ opts) end
    TestEnv.put_env_on_exit(:goodbase_search, :stall, true)
    assert [%{status: :failed, retry_after: retry}] = more.(hd(page.groups).next_after).groups
    Application.put_env(:goodbase_search, :stall, false)
    assert %{results: [%{id: "2"}], groups: [%{next_after: nil}]} = more.(retry)
  end

  test "server and profile limits apply before executing search and suggestion queries" do
    Repo.query!("""
    INSERT INTO search_test_customers
    SELECT i, 1, 'Tied', 'active' FROM generate_series(10, 110) i
    """)

    opts = [resource: Names]
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Active])
    assert [] == Search.search!(1, "t", consumer: :command_palette).results
    assert length(Search.search!(1, "ti", consumer: :command_palette).results) == 8
    assert length(Search.suggest!(1, "tie", opts).results) == 8
    assert length(Search.suggest!(1, "tie", [limit: 25] ++ opts).results) == 25
    assert {:error, {:validation, _}} = Search.suggest(1, "tie", [limit: 26] ++ opts)
    assert {:error, {:validation, _}} = Search.suggest(1, "tie", resource: Picker, limit: 2)
    assert length(Search.search!(1, "tie", opts).results) == 20
    page = Search.search!(1, "tie", [limit: 100] ++ opts)
    assert Enum.map(page.results, & &1.id) == Enum.map(10..109, &to_string/1)

    assert [%{id: "110"}] =
             Search.search!(1, "tie", [limit: 100, after: page.next_after] ++ opts).results

    assert {:error, {:validation, _}} = Search.search(1, "tie", [limit: 101] ++ opts)
    assert {:error, {:validation, _}} = Search.search(1, String.duplicate("a", 501), opts)
    assert {:error, {:validation, _}} = Search.search(1, "", [filters: %{unknown: true}] ++ opts)
  end

  test "registry rejects public key collisions" do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Picker, People])

    assert_raise ArgumentError, ~r/duplicate search resource people/, fn ->
      Search.Catalog.validate!()
    end
  end

  test "resource compilation identifies the invalid declaration before a listing runs" do
    for {declaration, message} <- [
          {"field :name", ~r/BadResource: must define a scoped query/},
          {"field :name\nfield :note, source: [:notes, :body]\ndisplay do\n subtitle :note\nend\ndef query(_), do: nil",
           ~r/BadResource: .*:notes/},
          {"field :name\nmetadata :note, :string, source: [:notes, :body]\ndef query(_), do: nil",
           ~r/BadResource: .*:notes/},
          {"field :name\nprofile :picker do\n fields [:missing]\nend\ndef query(_), do: nil",
           ~r/BadResource: .*:missing/},
          {"field :name\nexpose do\n api only: [:search], metadata: [:missing]\nend\ndef query(_), do: nil",
           ~r/BadResource: invalid exposure/},
          {"field :nmae\ndef query(_), do: nil", ~r/BadResource: .*:nmae/},
          {"field :note, source: [:missing, :body]\ndef query(_), do: nil",
           ~r/BadResource: .*:missing/}
        ] do
      assert_raise ArgumentError, message, fn ->
        Code.compile_string("""
        defmodule GoodBase.SearchTest.BadResource do
          use GoodBase.Search.Resource, schema: GoodBase.SearchTest.Customer
          #{declaration}
        end
        """)
      end
    end
  end

  defp ranked_ids(query), do: query |> select([r], r.id) |> Repo.all()
  defp ids(query), do: query |> order_by(:id) |> ranked_ids()
end
