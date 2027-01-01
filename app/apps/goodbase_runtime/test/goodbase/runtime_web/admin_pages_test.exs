defmodule GoodBase.RuntimeWeb.AdminPagesTest do
  use GoodBaseWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.{Accounts, Instrumentation, Repo, TestEnv}
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production
  alias GoodBase.Runtime.Production.{Operator, Policy, Reads, Release}
  alias GoodBase.Runtime.Production.Storage.{AccessEvent, Approval, Incident}

  @unit "/admin/units/members.add"
  @access "/admin/runtime"

  setup %{conn: conn} do
    superadmin = superadmin_fixture()
    account = account_fixture(%{name: "Northwind"})
    other = account_fixture(%{name: "Contoso"})
    aliases = %{{"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add"}

    policy = [
      enabled: true,
      deployment: Ecto.UUID.generate(),
      policy_version: 1,
      accounts: [
        %{id: account.id, rules: [], aliases: aliases, capture_units: ["members.add"]},
        %{id: other.id, rules: []}
      ]
    ]

    TestEnv.put_env_on_exit(:goodbase_runtime, Production, policy)

    TestEnv.put_env_on_exit(:goodbase_runtime, Release,
      trusted_tls: true,
      release_id: "test",
      cursor_key: :crypto.strong_rand_bytes(32)
    )

    %{
      conn: log_in_user(conn, superadmin),
      superadmin: superadmin,
      account: account,
      other: other,
      policy: policy
    }
  end

  defp boot(c) do
    {:ok, :applied} = Operator.provision(c.policy, :absent)
    start_supervised!(Release)
    eventually(fn -> Process.whereis(Reads) end)
  end

  defp eventually(fun, n \\ 150)
  defp eventually(_, 0), do: flunk("Runtime did not start")
  defp eventually(fun, n), do: fun.() || (Process.sleep(20) && eventually(fun, n - 1))

  defp find(view, slug) do
    view |> form("#unit-examples-form", account: slug) |> render_submit()
    render_async(view)
  end

  defp rows(view, prefix),
    do: length(Regex.scan(~r/<tr[^>]* id="#{prefix}-/, render(view)))

  describe "the examples panel" do
    test "opens an example of an account the superadmin doesn't belong to, with no setup", c do
      boot(c)
      row = store(c, c.account)
      store(c, c.other, outcome: "failed")
      {:ok, view, _} = live(c.conn, @unit)

      find(view, c.account.slug)
      assert has_element?(view, "#example-#{row.id}", "Success")
      assert has_element?(view, "#example-#{row.id}", "812 ms")
      refute has_element?(view, "#unit-examples-table", "Failed")

      view |> element("#open-#{row.id}") |> render_click()
      render_async(view)
      assert has_element?(view, "#unit-example-detail", "1000 ms")
      assert has_element?(view, "#unit-example-events", "Page event finished")

      reads =
        Repo.all(
          from(e in AccessEvent,
            where: e.disposition == :attempt and e.operation in [:operation_examples, :incident],
            order_by: e.at,
            select: e.operation
          )
        )

      assert reads == [:operation_examples, :incident]

      assert Repo.exists?(
               from(e in AccessEvent,
                 where: e.user_id == ^c.superadmin.id and e.account_id == ^c.account.id
               )
             )
    end

    test "a new search reaches the last closed minute without a page refresh", c do
      boot(c)
      {:ok, view, _} = live(c.conn, @unit)
      find(view, c.account.slug)
      assert has_element?(view, "#unit-examples-empty")

      # The page's own window ended a minute before this example finished.
      row = store(c, c.account, at: DateTime.add(closed_minute(), -1))
      find(view, c.account.slug)
      assert has_element?(view, "#example-#{row.id}")
    end

    test "filters by outcome and build, and shows each example's build", c do
      boot(c)
      row = store(c, c.account)
      failed = store(c, c.account, outcome: "failed")
      old = store(c, c.account, build: "old-build")
      {:ok, view, _} = live(c.conn, @unit)

      search = fn filters ->
        view
        |> form("#unit-examples-form", [account: c.account.slug] ++ filters)
        |> render_submit()

        render_async(view)

        for {name, r} <- [row: row, failed: failed, old: old],
            has_element?(view, "#example-#{r.id}"),
            do: name
      end

      assert search.([]) == [:row, :failed, :old]
      assert has_element?(view, "#example-#{old.id}", "old-build")
      assert search.(outcome: "failed") == [:failed]
      assert search.(build: Instrumentation.build_id(), outcome: "") == [:row, :failed]
      assert search.(outcome: "exception") == []
      assert has_element?(view, "#unit-examples-empty", "with these filters")
    end

    test "shows the next page on request", c do
      boot(c)
      for n <- 1..11, do: store(c, c.account, ago: n)
      {:ok, view, _} = live(c.conn, @unit)

      find(view, c.account.slug)

      assert rows(view, "example") == 10

      view |> element("#unit-examples-more") |> render_click()
      render_async(view)

      assert rows(view, "example") == 11

      refute has_element?(view, "#unit-examples-more")
    end

    test "tells no examples, not recorded, skipped and off apart", c do
      {:ok, view, _} = live(c.conn, @unit)
      assert has_element?(view, "#unit-examples-off", "Runtime is off")
      refute has_element?(view, "#unit-examples-form")

      boot(c)
      {:ok, view, _} = live(c.conn, @unit)
      refute has_element?(view, "#unit-examples-off")

      find(view, c.account.slug)
      assert has_element?(view, "#unit-examples-empty", "No examples")
      refute has_element?(view, "#unit-examples-skipped")

      find(view, c.other.slug)
      assert has_element?(view, "#unit-examples-empty", "Not recorded for this account")

      skip(c, c.other, "rate_limited", 40)
      skip(c, c.account, "cooldown", 2)
      find(view, c.account.slug)
      assert has_element?(view, "#unit-examples-skipped", "2 slow or failed events")
      assert has_element?(view, "#unit-examples-skipped", "one similar event a minute")
      refute has_element?(view, "#unit-examples-skipped", "limit")

      skip(c, c.account, "rate_limited", 3)
      find(view, c.account.slug)
      assert has_element?(view, "#unit-examples-skipped", "5 slow or failed events")

      assert has_element?(
               view,
               "#unit-examples-skipped",
               "6 new examples for one account and 60 for all accounts together"
             )
    end

    test "says so when no policy captures the unit, or the account isn't recorded",
         c do
      boot(c)
      {:ok, view, _} = live(c.conn, "/admin/units/members.remove")
      assert has_element?(view, "#unit-examples-not-captured", "members.remove")

      {:ok, view, _} = live(c.conn, @unit)
      find(view, account_fixture().slug)
      assert has_element?(view, "#unit-examples-account-error-0", "doesn't record")
      refute has_element?(view, "#unit-examples-empty")
    end

    test "stops at the next read when its superadmin loses that status", c do
      boot(c)
      row = store(c, c.account)
      {:ok, view, _} = live(c.conn, @unit)
      find(view, c.account.slug)
      Repo.update!(Ecto.Changeset.change(c.superadmin, superadmin: false))

      view |> element("#open-#{row.id}") |> render_click()
      render_async(view)
      refute has_element?(view, "#unit-example-detail")
      assert has_element?(view, "#unit-example-error", "superadmin access")
    end
  end

  describe "the access page" do
    test "approves a login for one account and revokes it", c do
      grant = oauth_access_fixture(c.superadmin, scopes: ["api:read"]).grant
      oauth_access_fixture(c.superadmin, scopes: ["api:read", "api:write"])
      person = oauth_access_fixture(user_fixture(), scopes: ["api:read"]).grant
      {:ok, view, _} = live(c.conn, @access)
      assert has_element?(view, "#runtime-off")

      boot(c)
      send(view.pid, :refresh)
      refute has_element?(view, "#runtime-off")
      assert has_element?(view, "#login-#{grant.id}", c.superadmin.email)
      refute has_element?(view, "#login-#{person.id}")

      assert rows(view, "login") == 1

      view |> element("#approve-#{grant.id}") |> render_click()
      view |> form("#approve-login-form", account: "north") |> render_change()
      assert has_element?(view, "#approve-login-accounts option", "Northwind")
      refute has_element?(view, "#approve-login-accounts option", "Contoso")

      view |> form("#approve-login-form", account: "nobody") |> render_submit()
      assert has_element?(view, "#approve-login-account-error-0", "doesn't record")
      assert Repo.all(Approval) == []

      view |> form("#approve-login-form", account: c.account.slug) |> render_submit()
      assert [%{account_id: id, approved_by: by}] = Repo.all(Approval)
      assert {id, by} == {c.account.id, c.superadmin.id}
      assert has_element?(view, "#approval-#{grant.id}-#{c.account.id}", "Northwind")

      view |> element("#revoke-#{grant.id}-#{c.account.id}") |> render_click()
      view |> element("#revoke-login-confirm") |> render_click()
      assert Repo.all(Approval) == []
      assert has_element?(view, "#login-#{grant.id}", "Nothing")
    end

    test "leaves out approvals and logins that have ended", c do
      grant = oauth_access_fixture(c.superadmin, scopes: ["api:read"]).grant
      past = DateTime.add(DateTime.utc_now(:second), -5)

      Repo.insert!(%Approval{
        grant_id: grant.id,
        account_id: c.account.id,
        approved_by: c.superadmin.id,
        approved_at: DateTime.add(past, -60),
        expires_at: past
      })

      {:ok, view, _} = live(c.conn, @access)
      assert has_element?(view, "#login-#{grant.id}", "Nothing")

      Repo.update!(Ecto.Changeset.change(grant, revoked_at: DateTime.utc_now()))
      send(view.pid, :refresh)
      refute has_element?(view, "#login-#{grant.id}")
      assert has_element?(view, "#runtime-logins-empty")
    end
  end

  test "with every account recorded, both pages take any active account, even a new one", c do
    [%{aliases: aliases} | _] = c.policy[:accounts]

    policy =
      Keyword.merge(c.policy,
        accounts: :all,
        rules: [],
        aliases: aliases,
        capture_units: ["members.add"]
      )

    Application.put_env(:goodbase_runtime, Production, policy)
    c = %{c | policy: policy}
    boot(c)
    new = account_fixture(%{name: "Fabrikam"})
    suspended = account_fixture(%{name: "Fabrikam Closed"})
    Repo.update!(Ecto.Changeset.change(suspended, status: :suspended))
    row = store(c, new)
    hidden = store(c, c.account)

    {:ok, view, _} = live(c.conn, @unit)
    find(view, new.slug)
    assert has_element?(view, "#example-#{row.id}", "812 ms")
    refute has_element?(view, "#example-#{hidden.id}")
    find(view, suspended.slug)
    assert has_element?(view, "#unit-examples-account-error-0", "doesn't record")

    grant = oauth_access_fixture(c.superadmin, scopes: ["api:read"]).grant
    {:ok, view, _} = live(c.conn, @access)
    view |> element("#approve-#{grant.id}") |> render_click()
    view |> form("#approve-login-form", account: "fabrikam") |> render_change()
    assert has_element?(view, "#approve-login-accounts option", "Fabrikam")
    refute has_element?(view, "#approve-login-accounts option", "Fabrikam Closed")

    view |> form("#approve-login-form", account: suspended.slug) |> render_submit()
    assert has_element?(view, "#approve-login-account-error-0", "doesn't record")
    view |> form("#approve-login-form", account: new.slug) |> render_submit()
    assert [%{account_id: id}] = Repo.all(Approval)
    assert id == new.id
  end

  test "anyone but a superadmin gets a 404 from both pages", %{account: account} do
    owner = user_fixture()
    account_user_fixture(owner, account, :owner)

    for path <- [@unit, @access] do
      assert_error_sent(404, fn -> build_conn() |> log_in_user(owner) |> get(path) end)
    end

    refute Accounts.get_user!(owner.id).superadmin
  end

  defp closed_minute, do: %{DateTime.utc_now(:second) | second: 0}

  defp skip(c, account, reason, count) do
    Repo.insert!(%AccessEvent{
      at: DateTime.add(DateTime.utc_now(), -600),
      request_id: "req_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      operation: :drops,
      disposition: :complete,
      deployment: c.policy[:deployment],
      account_id: account.id,
      generation: 1,
      actor: :system,
      rule_id: "save",
      runtime_id: Context.id("ri_"),
      gap_codes: [reason],
      count: count
    })
  end

  defp store(c, account, opts \\ []) do
    at =
      Keyword.get_lazy(opts, :at, fn ->
        DateTime.add(DateTime.utc_now(), -600 - Keyword.get(opts, :ago, 0))
      end)

    at = %{at | microsecond: {elem(at.microsecond, 0), 6}}
    # A claim reserves 4 s and seals 5 s after its trigger, but never later than
    # now, so an example that finished a moment ago still stores in order.
    now = DateTime.utc_now()
    reserved_at = Enum.min([DateTime.add(at, 4), now], DateTime)
    sealed_at = Enum.min([DateTime.add(at, 5), now], DateTime)
    iso = DateTime.to_iso8601(at)
    trigger = Context.id("ev_")
    epoch = Context.id("ep_")
    "ep_" <> hex = epoch
    {:ok, policy} = Policy.parse(c.policy)

    evidence = %{
      "revision" => Context.id("rev_"),
      "duration_us" => 1_000_000,
      "threshold_us" => 750_000,
      "db" => %{
        "observed_queries" => 0,
        "timed_queries" => 0,
        "query_time_us" => 0,
        "repeated" => nil
      },
      "coverage" => %{
        "requested" => [iso, iso],
        "observed" => [iso, iso],
        "observation_end" => true,
        "gaps" => [],
        "sources" => %{"db" => "complete", "liveview" => "complete", "trace" => "disabled"},
        "complete" => true,
        "omitted" => 0,
        "truncated" => false
      },
      "events" => [
        %{
          "event_id" => trigger,
          "seq" => "1",
          "kind" => "lv.event",
          "phase" => "stop",
          "at" => iso,
          "duration_us" => 1_000_000
        }
      ],
      "operation" => %{
        "status" => "complete",
        "name" => "members.invite",
        "revision" => 1,
        "build_id" => Keyword.get(opts, :build, Instrumentation.build_id()),
        "duration_us" => 812_000,
        "outcome" => Keyword.get(opts, :outcome, "success"),
        "completed_at" => iso
      }
    }

    %Incident{
      id: Context.id("inc_"),
      deployment: c.policy[:deployment],
      account_id: account.id,
      generation: Policy.pin(policy).generation,
      runtime_id: Context.id("ri_"),
      release_id: "test",
      epoch: epoch,
      root_id: Context.id("root_"),
      rule_id: "save",
      action: "members.add",
      observation_id: Context.id("obs_" <> hex <> "_"),
      trigger_event_id: trigger,
      triggered_at: at,
      expires_at: DateTime.add(at, 86_400),
      reserved_at: reserved_at,
      pending_until: DateTime.add(at, 15),
      reserved_bytes: 49_152,
      projection: "prod-operation-v1"
    }
    |> Repo.insert!()
    |> Ecto.Changeset.change(
      state: :sealed,
      sealed_at: sealed_at,
      reserved_bytes: nil,
      pending_until: nil,
      evidence: evidence,
      encoded_bytes: byte_size(Jason.encode!(evidence))
    )
    |> Repo.update!()
  end
end
