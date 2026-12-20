defmodule GoodBase.Search.PaidVectorsTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.{Authorization, Repo, Search, Spending, SpendingFixtures, TestEnv}
  alias GoodBase.Search.PaidVectorsTest.{Customers, Docs, Legacy, Provider}
  alias GoodBase.Search.Vectors
  alias GoodBase.Search.Vectors.{Batch, Manifest, Model, Paid, SpendAdapter}
  alias GoodBase.SearchExample.Customer
  alias GoodBase.Spending.Gate

  if System.get_env("SEARCH_VECTOR_TEST") != "1",
    do: @moduletag(skip: "requires vector migrations")

  @policy %{
    classification: "public",
    redaction: "strict",
    tools: [],
    model_id: "paid",
    max_inputs: 5,
    max_bytes: 100,
    tokens_per_byte: 1,
    overhead: 1
  }
  @model [
    provider: Provider,
    model: "tiny",
    dimensions: 2,
    cutoff: 1.0,
    external: false,
    billing: {:spending, interactive: "search.query", background: "search.job"}
  ]
  setup do
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Docs])
    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{"paid" => @model})
    TestEnv.put_env_on_exit(:goodbase, PgFlow, false)
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    {:ok, scope} = Authorization.load_scope(user_scope_fixture(user), account)
    admin = user_scope_fixture(superadmin_fixture())

    op =
      SpendingFixtures.operation("search", %{
        adapter: SpendAdapter,
        timeout: 10,
        permission: "search:query",
        policy: @policy
      })

    SpendingFixtures.install(%{"search.query" => op})

    for target <- [
          "installation",
          "account/" <> account.id,
          "principal/" <> user.id,
          "operation/" <> account.id <> "/search.query",
          "provider/recording",
          "sku/tiny"
        ] do
      assert {:ok, 1} =
               Spending.set_policy(admin, target, 0, %{"money" => 100, "calls" => 10}, "setup")
    end

    assert {:ok, _} = Vectors.stage("paid")
    Repo.query!("UPDATE search_embedding_models SET state='active' WHERE id='paid'")
    {:ok, m} = Model.fetch("paid", ["active"])
    %{m: m, scope: scope}
  end

  test "a matching query can reclaim an expired pre-dispatch invocation", %{m: m, scope: scope} do
    Repo.query!("SET LOCAL TIME ZONE 'Asia/Tokyo'")
    key = Ecto.UUID.generate()
    owner = scope.account.id
    user = scope.user.id
    invocation = Ecto.UUID.load!(binary_part(Manifest.digest(key), 0, 16))

    {:ok, original} =
      Paid.create(
        m,
        %{account_id: owner, user_id: user},
        owner,
        "query",
        ["hi"],
        owner <> "/" <> user,
        invocation
      )

    assert {:error, _} = Paid.query(m, scope, "hi", key, [])
    expire_leases()
    assert {:error, _} = Paid.query(m, scope, "changed", key, [])
    assert {:ok, [_]} = Paid.query(m, scope, "hi", key, [])
    assert Repo.get!(Manifest, original.id).state == "complete"
    assert_received {:sent, ["hi"], false}
    refute_received {:sent, _, _}
  end

  defp expire_leases do
    Repo.query!(
      "UPDATE paid_embedding_batches SET lease_until=clock_timestamp()-interval '1 second' WHERE state='leased'"
    )
  end

  test "interactive replay cannot resend, invalid vectors still settle", %{m: m, scope: scope} do
    key = Ecto.UUID.generate()
    assert {:ok, [_]} = Paid.query(m, scope, "hi", key, [])
    assert_received {:sent, ["hi"], false}
    assert {:error, _} = Paid.query(m, scope, "hi", key, [])
    assert {:error, _} = Paid.query(m, scope, "new", key, [])
    refute_received {:sent, _, _}
    Process.put(:response, :bad)
    assert {:error, _} = Paid.query(m, scope, "hi", nil, [])
    assert [[2]] = Repo.query!("SELECT count(*) FROM spending_calls WHERE state='confirmed'").rows
  end

  test "malformed vector with valid billing settles without a usable result", %{
    m: m,
    scope: scope
  } do
    Process.put(:response, :malformed)
    assert {:error, _} = Paid.query(m, scope, "hi", nil, [])
    assert [["confirmed"]] = Repo.query!("SELECT state FROM spending_calls").rows
  end

  test "similarity authorizes the seed while excluding it from candidates", %{scope: scope} do
    Search.index!(scope, Docs, %{id: "seed", content: "hi"})

    assert {:ok, %{data: []}} =
             Search.similar(scope, {:id, "seed"}, resource: Docs, strategy: :semantic)

    assert_received {:sent, ["hi"], false}
  end

  test "a stale owner cannot send a private seed after becoming a member", %{scope: scope} do
    id = private_document(scope)
    downgrade(scope)

    assert {:error, _} =
             Search.similar(scope, {:id, id}, resource: Customers, strategy: :semantic)

    refute_received {:sent, _, _}
  end

  test "ranking and hydration use the membership after embedding", %{scope: scope} do
    private_document(scope)
    Process.put(:during, fn -> downgrade(scope) end)

    assert {:ok, %{coverage: %{total: 0}}} =
             Search.retrieve(scope, "secret",
               resource: Customers,
               strategy: :hybrid,
               count_mode: :estimated
             )

    assert_received {:sent, ["secret"], false}
  end

  test "keyword fallback respects a downgrade during a failed embedding", %{scope: scope} do
    private_document(scope)
    Process.put(:during, fn -> downgrade(scope) end)
    Process.put(:response, :offline)

    assert {:ok, %{strategy: :keyword, data: []}} =
             Search.retrieve(scope, "secret",
               resource: Customers,
               strategy: :hybrid,
               count_mode: :estimated
             )

    assert_received {:sent, ["secret"], false}
  end

  test "a seed hidden during embedding cannot be used to serve similar records", %{scope: scope} do
    id = private_document(scope)
    Process.put(:during, fn -> downgrade(scope) end)

    assert {:error, :spending_denied} =
             Search.similar(scope, {:id, id}, resource: Customers, strategy: :semantic)

    assert_received {:sent, ["secret"], false}
  end

  defp private_document(scope) do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [Customers])

    Repo.query!(
      "CREATE TEMP TABLE search_example_customers(id bigserial PRIMARY KEY, account_id uuid, name text, email text, status text, tier text)"
    )

    customer =
      Repo.insert!(%Customer{account_id: scope.account.id, name: "owner", email: "secret"})

    Search.index!(Customers, customer)
    to_string(customer.id)
  end

  defp downgrade(scope) do
    member = Authorization.template_role(scope.account.id, "member")

    Repo.query!(
      "UPDATE account_user_roles SET role_id=$1::text::uuid WHERE account_user_id=$2::text::uuid",
      [member.id, scope.account_user.id]
    )
  end

  test "a rotated service before reserve releases ownership and allows the next payer", %{
    scope: scope,
    m: m
  } do
    bot = grant(scope)

    Repo.query!("UPDATE service_accounts SET generation=generation+1 WHERE id=$1::text::uuid", [
      bot.id
    ])

    verify_next_payer(scope, m)

    assert [["denied", false]] =
             Repo.query!(
               "SELECT b.state, i.active FROM paid_embedding_batches b JOIN paid_embedding_items i ON i.batch_id=b.id WHERE b.payer_key=$1",
               [scope.account.id]
             ).rows
  end

  test "rotation after reserve releases cancelled chunks and lets the next payer run", %{
    scope: scope,
    m: m
  } do
    bot = grant(scope)

    Repo.query!("""
    CREATE FUNCTION pg_temp.rotate_payer() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      UPDATE service_accounts SET generation=generation+1 WHERE id=TG_ARGV[0]::uuid;
      RETURN NEW;
    END $$
    """)

    Repo.query!("""
    CREATE TRIGGER rotate_payer AFTER INSERT ON spending_calls
    FOR EACH ROW EXECUTE FUNCTION pg_temp.rotate_payer('#{bot.id}')
    """)

    verify_next_payer(scope, m)

    assert [["cancelled", "denied", false]] =
             Repo.query!(
               """
               SELECT c.state, b.state, i.active FROM paid_embedding_batches b
               JOIN paid_embedding_items i ON i.batch_id=b.id
               JOIN spending_calls c ON c.execution_id=b.execution_id
               WHERE b.payer_key=$1
               """,
               [scope.account.id]
             ).rows
  end

  test "a reservation expiring before the send claim releases the batch", %{scope: scope, m: m} do
    grant(scope)
    Search.index!(scope, Docs, %{id: "a", content: "hello"})

    Repo.query!("""
    CREATE FUNCTION pg_temp.expire_reservation() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      NEW.due_at='2020-01-01';
      RETURN NEW;
    END $$
    """)

    Repo.query!("""
    CREATE TRIGGER expire_reservation BEFORE INSERT ON spending_calls
    FOR EACH ROW EXECUTE FUNCTION pg_temp.expire_reservation()
    """)

    assert {:ok, %{embedded: 0, retry?: true}} = Batch.drain(m, 1)
    refute_received {:sent, _, _}
    assert [["cancelled"]] = Repo.query!("SELECT state FROM spending_calls").rows
    assert [[false]] = Repo.query!("SELECT active FROM paid_embedding_items").rows
  end

  test "stale input before dispatch releases untouched chunks", %{scope: scope, m: m} do
    grant(scope)
    for id <- ["a", "b"], do: Search.index!(scope, Docs, %{id: id, content: id})

    Repo.query!("""
    CREATE FUNCTION pg_temp.invalidate_input() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      UPDATE search_documents SET requested_generation=requested_generation+1
      WHERE active_version_id=NEW.version_id;
      RETURN NEW;
    END $$
    """)

    Repo.query!("""
    CREATE TRIGGER invalidate_input AFTER INSERT ON paid_embedding_items
    FOR EACH ROW WHEN (NEW.ordinal=1) EXECUTE FUNCTION pg_temp.invalidate_input()
    """)

    assert {:ok, %{embedded: 0, retry?: true}} = Batch.drain(m, 2)
    refute_received {:sent, _, _}
    assert [[2]] = Repo.query!("SELECT count(*) FROM paid_embedding_items WHERE NOT active").rows
    assert {:ok, %{embedded: 1}} = Batch.drain(m, 2)
  end

  test "background claims respect operation input count", %{scope: scope, m: m} do
    grant(scope)
    for id <- 1..6, do: Search.index!(scope, Docs, %{id: to_string(id), content: "doc#{id}"})
    assert {:ok, %{embedded: 5}} = Batch.drain(m, 32)
    assert {:ok, %{embedded: 1}} = Batch.drain(m, 32)
    assert [[0]] = Repo.query!("SELECT count(*) FROM paid_embedding_items WHERE active").rows
  end

  test "background claims fit total bytes and quoted token ceiling", %{scope: scope, m: m} do
    grant(scope)

    for id <- 1..2,
        do: Search.index!(scope, Docs, %{id: to_string(id), content: String.duplicate("a", 50)})

    assert {:ok, %{embedded: 1}} = Batch.drain(m, 32)
    assert {:ok, %{embedded: 1}} = Batch.drain(m, 32)
  end

  test "the per-call price ceiling can bind before token count", %{scope: scope, m: m} do
    grant(scope)
    op = Gate.operation("search.job")
    SpendingFixtures.install(%{"search.job" => %{op | price_ceiling: 6}})
    for id <- ["a", "b"], do: Search.index!(scope, Docs, %{id: id, content: "hello"})
    assert {:ok, %{embedded: 1}} = Batch.drain(m, 32)
    assert {:ok, %{embedded: 1}} = Batch.drain(m, 32)
  end

  test "oversized single input stays unclaimed while valid work proceeds", %{scope: scope, m: m} do
    grant(scope)
    Search.index!(scope, Docs, %{id: "a", content: String.duplicate("a", 101)})
    Search.index!(scope, Docs, %{id: "b", content: "ok"})
    assert {:ok, %{embedded: 1}} = Batch.drain(m, 32)
    assert_received {:sent, ["ok"], false}
    assert {:ok, %{embedded: 0}} = Batch.drain(m, 32)
    refute_received {:sent, _, _}
    assert [[0]] = Repo.query!("SELECT count(*) FROM paid_embedding_items WHERE active").rows
  end

  test "outage retains exposure and blocks duplicate send", %{m: m, scope: scope} do
    Process.put(:response, :offline)
    key = Ecto.UUID.generate()
    for _ <- 1..2, do: assert({:error, _} = Paid.query(m, scope, "hi", key, []))
    expire_leases()
    assert {:error, _} = Paid.query(m, scope, "hi", key, [])
    assert_received {:sent, _, false}
    refute_received {:sent, _, _}
    assert [["uncertain"]] = Repo.query!("SELECT state FROM spending_calls").rows
  end

  test "no sponsor or grant means no transport or diagnostic split", %{m: m, scope: scope} do
    Search.index!(scope, Docs, %{id: "a", content: "hello"})
    Repo.query!("SET LOCAL TIME ZONE 'America/New_York'")
    assert {:error, _} = Paid.probe(m)
    assert {:ok, %{embedded: 0, retry?: true}} = Batch.drain(m, 2)
    assert {:ok, %{wake_at: %DateTime{} = due}} = Batch.drain(m, 2)

    assert DateTime.diff(due, DateTime.utc_now()) in 290..301

    assert [[^due]] =
             Repo.query!("SELECT retry_after FROM paid_embedding_cooldowns").rows

    refute_received {:sent, _, _}
    assert [[0]] = Repo.query!("SELECT count(*) FROM search_embedding_failures").rows
  end

  test "legacy coverage and transport bounds fail closed", %{m: m, scope: scope} do
    TestEnv.put_env_on_exit(:goodbase, Spending, covered_account_ids: [scope.account.id])
    assert {:error, _} = Paid.query(%{m | billing: nil}, scope, "hi", nil, [])

    assert {:error, _} =
             SpendAdapter.bound(%{model_id: "paid", inputs: List.duplicate("a", 6)}, @policy)

    assert {:error, _} = Model.generate(m, ["hi"], :query)
  end

  defp grant(scope, limit \\ 100) do
    alias GoodBase.Search.Vectors.Authority
    alias GoodBase.ServiceAccounts

    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts,
      safe_permissions: ["search:paid_embed"],
      resolvers: [search_paid: Authority]
    )

    {:ok, bot} = ServiceAccounts.create(scope, %{name: "search", purpose: "index"})

    {:ok, bot} =
      ServiceAccounts.replace_permissions(scope, bot.id, ["search:paid_embed"],
        lock_version: bot.lock_version,
        reason: "test"
      )

    Repo.query!("UPDATE service_accounts SET daily_usd_cents=1 WHERE id=$1::text::uuid", [bot.id])

    op =
      SpendingFixtures.operation("search", %{
        adapter: SpendAdapter,
        timeout: 10,
        permission: "search:paid_embed",
        policy: @policy,
        maximum: %{"tokens" => 100},
        price_ceiling: 100,
        authority: Authority
      })

    SpendingFixtures.install(%{"search.job" => op})

    entry = %{
      service_account_id: bot.id,
      generation: bot.generation,
      grant_id: Ecto.UUID.generate(),
      expires_at: DateTime.add(DateTime.utc_now(), 3600)
    }

    opts = Model.configured()["paid"]
    grants = Map.put(opts[:grants] || %{}, scope.account.id, entry)

    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{
      "paid" => Keyword.merge(opts, grants: grants, sponsor: scope.account.id)
    })

    admin = user_scope_fixture(superadmin_fixture())

    for target <- ["principal/" <> bot.id, "operation/" <> scope.account.id <> "/search.job"] do
      assert {:ok, 1} =
               Spending.set_policy(admin, target, 0, %{"money" => limit, "calls" => 10}, "setup")
    end

    bot
  end

  test "lifecycle batches persist their individual purpose", %{scope: scope, m: m} do
    grant(scope)

    for purpose <- ["reembed", "rollback"] do
      Search.index!(scope, Docs, %{id: purpose, content: purpose})
      assert {:ok, 1} = Batch.run(m, 1, purpose)

      assert [[^purpose]] =
               Repo.query!("SELECT purpose FROM paid_embedding_batches WHERE purpose=$1", [
                 purpose
               ]).rows
    end
  end

  test "background sends after commit and publishes once", %{scope: scope, m: m} do
    grant(scope)
    Search.index!(scope, Docs, %{id: "a", content: "hello"})
    assert {:ok, %{embedded: 1}} = Batch.drain(m, 1)
    assert_received {:sent, ["hello"], false}
    assert {:ok, %{embedded: 0}} = Batch.drain(m, 5)
    refute_received {:sent, _, _}
    assert {:ok, [_]} = Paid.probe(m)
  end

  test "ambiguous documents stay quarantined across batch-size changes", %{scope: scope, m: m} do
    grant(scope)
    Search.index!(scope, Docs, %{id: "a", content: "hello"})
    Process.put(:response, :offline)
    assert {:error, _} = Batch.drain(m, 1)
    assert_received {:sent, _, false}
    assert {:ok, %{embedded: 0}} = Batch.drain(m, 4)
    refute_received {:sent, _, _}
  end

  test "denied probe uses a new invocation and denied payer cools down", %{scope: scope, m: m} do
    grant(scope, 1)
    Search.index!(scope, Docs, %{id: "a", content: "hello"})
    assert {:ok, %{embedded: 0}} = Batch.drain(m, 1)
    assert [[1]] = Repo.query!("SELECT count(*) FROM paid_embedding_cooldowns").rows
    for _ <- 1..2, do: assert({:error, _} = Paid.probe(m))

    assert [[2]] =
             Repo.query!(
               "SELECT count(DISTINCT invocation_id) FROM paid_embedding_batches WHERE purpose='probe'"
             ).rows

    refute_received {:sent, _, _}
  end

  test "a cooled payer cannot starve another account with identical input", %{scope: scope, m: m} do
    grant(scope, 1)
    verify_next_payer(scope, m)
  end

  test "a missing grant defers only that payer", %{scope: scope, m: m} do
    verify_next_payer(scope, m)

    assert [[true]] =
             Repo.query!(
               "SELECT retry_after BETWEEN clock_timestamp() AND clock_timestamp()+interval '5 minutes' FROM paid_embedding_cooldowns WHERE payer_key=$1",
               [scope.account.id]
             ).rows

    assert [[0]] =
             Repo.query!("SELECT count(*) FROM paid_embedding_batches WHERE payer_key=$1", [
               scope.account.id
             ]).rows
  end

  defp verify_next_payer(scope, m) do
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    {:ok, other} = Authorization.load_scope(user_scope_fixture(user), account)
    grant(other)

    {:ok, 1} =
      Spending.set_policy(
        user_scope_fixture(superadmin_fixture()),
        "account/" <> account.id,
        0,
        %{"money" => 100, "calls" => 10},
        "setup"
      )

    for payer <- [scope, other], do: Search.index!(payer, Docs, %{id: "a", content: "same"})
    assert {:ok, %{embedded: 0, retry?: true}} = Batch.drain(m, 4)
    assert {:ok, %{embedded: 1, retry?: true}} = Batch.drain(m, 4)
    assert {:ok, %{wake_at: %DateTime{}}} = Batch.drain(m, 4)
    assert_received {:sent, ["same"], false}
    refute_received {:sent, _, _}

    assert [[id]] =
             Repo.query!(
               "SELECT d.account_id::text FROM search_embeddings e JOIN search_chunks c ON c.id=e.chunk_id JOIN search_documents d ON d.active_version_id=c.version_id"
             ).rows

    assert id == account.id
  end

  test "leased chunks are skipped and stale results never publish after a service rotation", %{
    scope: scope,
    m: m
  } do
    bot = grant(scope)
    Search.index!(scope, Docs, %{id: "a", content: "hello"})

    Process.put(:during, fn ->
      assert {:ok, %{embedded: 0, wake_at: %DateTime{} = due}} = Batch.drain(m, 5)

      assert [[^due]] =
               Repo.query!("SELECT lease_until FROM paid_embedding_batches").rows

      Repo.query!("UPDATE service_accounts SET generation=generation+1 WHERE id=$1::text::uuid", [
        bot.id
      ])
    end)

    assert {:error, _} = Batch.drain(m, 1)
    assert [[0]] = Repo.query!("SELECT count(*) FROM search_embeddings").rows
    assert [["confirmed"]] = Repo.query!("SELECT state FROM spending_calls").rows
  end

  test "expired lease with lost publish resumes the same effect without another bill", %{
    scope: scope,
    m: m
  } do
    grant(scope)
    Search.index!(scope, Docs, %{id: "a", content: "hello"})

    Process.put(:during, fn ->
      Repo.query!(
        "UPDATE paid_embedding_batches SET lease_until=clock_timestamp()-interval '1 second'"
      )
    end)

    assert {:error, _} = Batch.drain(m, 1)
    Process.delete(:during)
    assert {:ok, 0} = Batch.run(m, 10, "reembed")
    assert {:ok, 0} = Batch.run(m, 10, "rollback")
    assert {:error, _} = Batch.drain(m, 10)
    assert_received {:sent, _, false}
    refute_received {:sent, _, _}
    assert [["confirmed"]] = Repo.query!("SELECT state FROM spending_calls").rows
    assert [["quarantined"]] = Repo.query!("SELECT state FROM paid_embedding_batches").rows
  end

  test "an expired lost publish cannot release billed chunks when pricing is withdrawn", %{
    scope: scope,
    m: m
  } do
    grant(scope)
    Search.index!(scope, Docs, %{id: "a", content: "hello"})
    Process.put(:during, &expire_leases/0)
    assert {:error, _} = Batch.drain(m, 1)
    Process.delete(:during)
    op = Gate.operation("search.job")
    SpendingFixtures.install(%{"search.job" => %{op | ends: 1}})
    assert {:error, _} = Batch.drain(m, 1)
    assert [[true]] = Repo.query!("SELECT active FROM paid_embedding_items").rows
    assert_received {:sent, _, false}
    refute_received {:sent, _, _}
  end

  test "deletion during provider IO retains the charge without publishing", %{scope: scope, m: m} do
    grant(scope)
    Search.index!(scope, Docs, %{id: "a", content: "hello"})
    Process.put(:during, fn -> Search.delete(scope, Docs, "a") end)
    assert {:error, _} = Batch.drain(m, 1)
    assert [[0]] = Repo.query!("SELECT count(*) FROM search_embeddings").rows
    assert [["confirmed"]] = Repo.query!("SELECT state FROM spending_calls").rows
  end

  test "covered sponsor blocks all accountless legacy paths before Torus", %{scope: scope} do
    TestEnv.put_env_on_exit(:goodbase, Spending, covered_account_ids: [scope.account.id])
    TestEnv.put_env_on_exit(:goodbase_search, :legacy_probe, self())

    opts =
      @model
      |> Keyword.delete(:billing)
      |> Keyword.merge(sponsor: scope.account.id, provider: Legacy)

    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{"legacy" => opts})
    assert {:ok, _} = Vectors.stage("legacy")
    {:ok, m} = Model.fetch("legacy", ["staged"])
    Search.index!(scope, Docs, %{id: "a", content: "hello"})
    Repo.query!("UPDATE search_documents SET account_id=NULL WHERE resource='paid_docs'")
    results = [Paid.query(m, %{}, "hi", nil, []), Paid.probe(m), Batch.drain(m, 2)]
    refute_received :legacy_request
    assert Enum.all?(results, &match?({:error, :spending_denied}, &1))
  end
end
