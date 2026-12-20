defmodule GoodBase.SearchWeb.AdminLiveTest do
  use GoodBaseWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import GoodBase.AccountsFixtures, only: [account_fixture: 0]
  alias GoodBase.{Accounts, Audit, Repo, TestEnv}
  alias GoodBase.Search.{Maintenance, Vectors}

  defmodule ScheduledAccounts do
    use GoodBase.Search.Resource, schema: GoodBase.Accounts.Account, name: :scheduled_accounts
    field :name

    index do
      track(:scheduled)
      freshness(:eventual)
    end

    def query(_scope), do: GoodBase.Accounts.Account
  end

  defmodule Guides do
    use GoodBase.Search.Collection, name: :guides, sync: :sync

    retrieval do
      embeddings(true)
    end

    def authorized?(_), do: true
    def can_write?(_, _), do: true
  end

  defmodule Provider do
    @behaviour Torus.Embedding
    def embedding_model(opts), do: opts[:model]

    def generate(terms, opts) do
      if pid = Application.get_env(:goodbase_search, :admin_test_pid),
        do: send(pid, :embedding_call)

      if opts[:model] == "previous" and Enum.any?(terms, &String.contains?(&1, "reject")),
        do: raise("invalid input")

      for _ <- terms, do: Pgvector.new([1.0, 2.0])
    end
  end

  test "ordinary users cannot see installation status", context do
    %{conn: conn} = register_and_log_in_user(context)
    assert_error_sent(404, fn -> get(conn, "/admin/search") end)
  end

  test "refresh blocks repairs if embedding configuration becomes invalid", context do
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Guides])
    %{conn: conn} = register_and_log_in_superadmin(context)
    {:ok, view, _} = live(conn, "/admin/search")
    view |> element("#reindex-guides") |> render_click()
    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, %{"invalid" => []})
    view |> element("#repair-search-confirm") |> render_click()
    assert has_element?(view, "#reindex-guides[disabled]")
    refute has_element?(view, "#repair-search")
    assert Maintenance.status(Guides).backfill == nil
  end

  test "refresh reports scheduled progress without advancing the sweep or exposing its cursor",
       context do
    TestEnv.put_env_on_exit(:goodbase_search, :resources, [ScheduledAccounts])
    %{conn: conn} = register_and_log_in_superadmin(context)
    account_fixture()
    account_fixture()
    {:ok, view, _} = live(conn, "/admin/search")
    refute has_element?(view, "#scheduled-scheduled_accounts")

    assert {:ok, %{phase: "sources", cursor: cursor}} =
             Maintenance.scheduled(ScheduledAccounts, batch_size: 1)

    view |> element("#refresh-search") |> render_click()
    assert has_element?(view, "#scheduled-scheduled_accounts", "sources · 1 requested")
    refute has_element?(view, "#index-scheduled_accounts", cursor)
    assert Maintenance.status(ScheduledAccounts).scheduled.cursor == cursor

    assert {:ok, %{phase: "identities"}} = Maintenance.scheduled(ScheduledAccounts)
    assert {:ok, %{finished: true}} = Maintenance.scheduled(ScheduledAccounts)
    view |> element("#refresh-search") |> render_click()
    assert has_element?(view, "#scheduled-scheduled_accounts", "Sweep complete")
    refute has_element?(view, "#scan-scheduled_accounts")
  end

  test "a new session resumes a saved scan without displaying source identifiers", context do
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Guides])
    scope = %{account: %{id: Ecto.UUID.generate()}}

    for id <- ~w(private-a private-b),
        do: GoodBase.Search.index!(scope, Guides, %{id: id, content: "guide"})

    assert {:ok, %{finished: false}} = Maintenance.reindex(Guides, batch_size: 1, max_batches: 1)
    %{conn: conn} = register_and_log_in_superadmin(context)
    {:ok, view, _} = live(conn, "/admin/search")
    assert has_element?(view, "p", "Keyword search only")
    assert has_element?(view, "#scan-guides", "1 requested · Checkpoint saved")
    refute has_element?(view, "#index-guides", "private-a")
    view |> element("#reindex-guides") |> render_click()
    view |> element("#repair-search-confirm") |> render_click()
    assert has_element?(view, "#scan-guides", "2 requested · Scan complete")
    refute has_element?(view, "#scan-guides", "Reindex to resume")
  end

  if System.get_env("SEARCH_VECTOR_TEST") != "1", do: @tag(skip: "requires vector migrations")

  test "refresh tracks rollback and exhausted chunks without calling the provider", context do
    models =
      for id <- ~w(previous current),
          into: %{},
          do: {id, [provider: Provider, model: id, dimensions: 2, cutoff: 1.0, external: false]}

    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Guides])
    TestEnv.put_env_on_exit(:goodbase_search, :embedding_models, models)
    TestEnv.put_env_on_exit(:goodbase, PgFlow, false)
    %{conn: conn} = register_and_log_in_superadmin(context)

    for id <- ~w(previous current) do
      assert {:ok, _} = Vectors.stage(id)
      assert {:ok, _} = Vectors.activate(id, evaluated: true, rollback_seconds: 600)
    end

    scope = %{account: %{id: Ecto.UUID.generate()}}
    for id <- ~w(ok reject), do: GoodBase.Search.index!(scope, Guides, %{id: id, content: id})
    for _ <- 1..3, do: assert({:ok, _} = Vectors.rollback("previous"))
    previous = Enum.find(Vectors.status().models, &(&1.id == "previous"))
    card = "#model-#{Base.url_encode64(previous.id, padding: false)}"
    deadline = DateTime.to_iso8601(previous.protected_until)
    TestEnv.put_env_on_exit(:goodbase_search, :admin_test_pid, self())
    {:ok, view, _} = live(conn, "/admin/search")
    assert has_element?(view, card, "Rollback coverage")
    assert has_element?(view, card, "1 / 2")
    assert has_element?(view, card, "1 failed")
    assert has_element?(view, "#{card} time[datetime='#{deadline}']")
    assert has_element?(view, "#retry-guides[disabled]")

    assert {:ok, _} = Vectors.cancel("previous")
    view |> element("#refresh-search") |> render_click()
    refute has_element?(view, card, "Rollback coverage")
    assert has_element?(view, card, "retired")
    assert has_element?(view, card, "start rollback before the deadline")
    refute has_element?(view, card, "reembed")

    assert {:ok, _} = Vectors.rollback("previous")

    Repo.query!("""
    UPDATE search_embedding_models SET protected_until = clock_timestamp() - interval '1 second'
    WHERE id = 'previous'
    """)

    view |> element("#refresh-search") |> render_click()
    assert has_element?(view, card, "reset failed chunks")
    assert has_element?(view, card, "Resume rollback")
    refute has_element?(view, card, "no longer available")

    assert {:ok, _} = Vectors.cancel("previous")
    view |> element("#refresh-search") |> render_click()
    assert has_element?(view, card, "retired")
    assert has_element?(view, card, "1 failed")
    assert has_element?(view, card, "Rollback is no longer available")
    refute has_element?(view, card, "reset failed chunks")
    refute has_element?(view, card, "Resume rollback")
    refute has_element?(view, card, "reembed")
    refute_received :embedding_call
  end

  test "refresh shows pending dependency fanouts separately from documents", context do
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Guides])
    %{conn: conn} = register_and_log_in_superadmin(context)
    {:ok, view, _} = live(conn, "/admin/search")
    Repo.query!("SELECT goodbase_search_invalidate('guides', 'author', '1')")
    view |> element("#refresh-search") |> render_click()
    assert has_element?(view, "#index-guides", "0 pending · 0 held")
    assert has_element?(view, "#index-guides", "Pending dependency fanouts: 1")
  end

  test "a repair requires confirmation and current superadmin rights", context do
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Guides])
    %{conn: conn, user: user} = register_and_log_in_superadmin(context)
    {:ok, view, _} = live(conn, "/admin/search")
    assert has_element?(view, "#retry-guides[disabled]")
    view |> element("#reindex-guides") |> render_click()
    assert has_element?(view, "#repair-search-confirm")
    assert Maintenance.status(Guides).backfill == nil
    {:ok, _} = Accounts.set_superadmin(user, false)
    view |> element("#repair-search-confirm") |> render_click()
    assert_redirect(view, "/dashboard")
    assert Maintenance.status(Guides).backfill == nil
  end

  test "confirming starts one scan and refresh does not restart it", context do
    TestEnv.put_env_on_exit(:goodbase_search, :collections, [Guides])
    %{conn: conn, user: user} = register_and_log_in_superadmin(context)

    TestEnv.put_env_on_exit(:goodbase, Audit,
      api_key: Ecto.UUID.generate(),
      base_url: "https://goodaudit.test"
    )

    {:ok, view, _} = live(conn, "/admin/search")
    view |> element("#reindex-guides") |> render_click()
    view |> element("#repair-search-confirm") |> render_click()
    refute has_element?(view, "#repair-search")
    assert %{finished_at: finished} = Maintenance.status(Guides).backfill
    assert finished
    view |> element("#refresh-search") |> render_click()
    assert Maintenance.status(Guides).backfill.finished_at == finished

    assert [[actor]] =
             Repo.query!("""
             SELECT input->'entry'->>'actor_id' FROM pgflow.runs WHERE flow_slug = 'audit_deliver'
             AND input->'entry'->>'action' = 'search.reindexed' AND input->'entry'->>'resource_id' = 'guides'
             """).rows

    assert actor == user.id
  end
end
