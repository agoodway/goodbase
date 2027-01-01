defmodule GoodBase.Runtime.Production.CaptureUnitsTest do
  # Not async: these tests publish their own feature catalog.
  use GoodBaseWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias GoodBase.{Accounts, AccountsFixtures, Features, Instrumentation, Repo}
  alias GoodBase.Accounts.Scope
  alias GoodBase.Runtime.Fixtures
  alias GoodBase.Runtime.Production.{Collector, EventBuffer, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.Storage.Incident
  alias Phoenix.LiveView.Socket

  defmodule Orders do
    @behaviour GoodBase.Features.Source

    def feature do
      %{
        id: "orders",
        units: [
          unit("orders.checkout", [{"orders.checkout", 2}]),
          unit("orders.import", ["orders.import", "orders.notify"]),
          unit("orders.nightly", ["orders.nightly"])
        ]
      }
    end

    defp unit(id, operations),
      do: %{id: id, name: id, operations: operations, outcomes: %{success: "it is done"}}
  end

  # members.add with its entry point moved to another page event.
  defmodule Moved do
    @behaviour GoodBase.Features.Source

    alias GoodBaseWeb.Features.Members

    def feature do
      %{units: [unit | _]} = Members.feature()
      live = GoodBase.Runtime.Production.CaptureUnitsTest.CheckoutLive
      %{id: "members", units: [%{unit | entrypoints: [{live, "invite"}]}]}
    end
  end

  # Four units with an entry point each, for the eight-rule limit.
  defmodule Shop do
    @behaviour GoodBase.Features.Source

    @live GoodBase.Runtime.Production.CaptureUnitsTest.CheckoutLive

    def feature do
      %{id: "shop", units: for(name <- ~w(a b c d e), do: unit(name))}
    end

    defp unit(name) do
      %{
        id: "shop." <> name,
        name: name,
        operations: ["shop." <> name],
        entrypoints: [{@live, name}],
        outcomes: %{success: "it is done"}
      }
    end
  end

  defmodule CheckoutLive do
    use Phoenix.LiveView

    def mount(_, %{"user" => user_id, "account" => account_id}, socket) do
      account = Repo.get!(Accounts.Account, account_id)
      user = Accounts.get_user!(user_id)
      member = Accounts.get_account_user(user, account)
      scope = %Scope{user: user, account: account, account_user: member}
      {:ok, assign(socket, current_scope: scope, current_account: account)}
    end

    def render(assigns),
      do: ~H|<form id="order" phx-submit="place"><input name="note" /><input name="as" /></form>|

    def handle_event("place", %{"as" => as, "note" => note}, socket) do
      scope = socket.assigns.current_scope
      place = fn result -> fn -> query(note) && result end end

      case as do
        "crash" -> order(scope, fn -> query(note) && raise("private error #{note}") end)
        "nested" -> order(scope, fn -> order(scope, place.(:success)) end)
        "repeated" -> for _ <- 1..2, do: order(scope, place.(:success))
        "foreign" -> order(nil, place.(:success))
        outcome -> order(scope, place.(String.to_existing_atom(outcome)))
      end

      {:noreply, socket}
    end

    defp order(scope, fun),
      do: Instrumentation.operation(scope, "orders.checkout", [revision: 2, classify: & &1], fun)

    defp query(note), do: Repo.query!("SELECT 'private sql', $1::text", [note])
  end

  @place {"GoodBase.Runtime.Production.CaptureUnitsTest.CheckoutLive", "place"}
  @aliases %{
    @place => "orders.checkout",
    {"GoodBaseWeb.AccountUserFormComponent", "save"} => "members.add",
    {"GoodBaseWeb.AccountUsersLive", "delete"} => "members.remove"
  }
  @units ["orders.checkout", "members.add", "members.remove"]

  setup do
    on_exit(fn -> Features.publish!() end)
    members = {"members", GoodBaseWeb.Features.Members}
    Features.publish!(sources: [members, {"orders", Orders}, {"shop", Shop}], strict: true)
    {fixture, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    %{fixture: fixture}
  end

  describe "a policy" do
    test "takes a unit's operation from the catalog", c do
      assert {:ok, policy} = parse(c, @aliases, @units)
      assert [{:all, settings}] = Policy.settings(policy)

      assert Policy.captures(settings) == %{
               "orders.checkout" => {"orders.checkout", 2},
               "members.add" => {"members.invite", 1},
               "members.remove" => {"members.remove", 1}
             }
    end

    test "names the unit it refuses and says why", c do
      for {unit, aliases, reason} <- [
            {"orders.refund", %{@place => "orders.refund"}, "is not a unit in this build"},
            {"orders.import", %{@place => "orders.import"}, "more than one operation"},
            {"orders.nightly", @aliases, "has no page event"},
            {"orders.checkout", %{@place => "checkout"}, "has no page event"},
            {"orders.checkout", %{{"Shop.CheckoutLive", "place"} => "orders.checkout"},
             "isn't a LiveView or component"},
            {"orders.checkout",
             %{@place => "orders.checkout", {inspect(Orders), "place"} => "orders.checkout"},
             "isn't a LiveView or component"}
          ] do
        log =
          capture_log(fn ->
            assert {:error, :invalid_policy} = parse(c, aliases, [unit])
          end)

        assert log =~ "captured unit #{inspect(unit)}"
        assert log =~ reason
      end
    end

    test "capture fits four units with both triggers in eight rules and refuses a ninth", c do
      both = [slow_ms: 750, exceptions: true]
      four = Map.new(~w(a b c d), &{"shop." <> &1, both})
      assert {:ok, policy} = shorthand(c, four)
      assert [{:all, settings}] = Policy.settings(policy)

      assert Enum.map(settings.rules, & &1.id) ==
               for(u <- ~w(a b c d), kind <- ~w(slow exception), do: "#{kind}.shop.#{u}")

      assert Map.keys(Policy.captures(settings)) == ~w(shop.a shop.b shop.c shop.d)

      for unit <- ~w(a b c d),
          do: assert(settings.aliases[{inspect(CheckoutLive), unit}] == "shop." <> unit)

      log =
        capture_log(fn ->
          nine = Map.put(four, "shop.e", slow_ms: 750)
          assert {:error, :invalid_policy} = shorthand(c, nine)
        end)

      assert log =~ "capture makes 9 rules, more than the 8 one settings block allows"
    end

    test "a captured unit that no rule matches is logged as a warning naming it (D11)", c do
      slow = %{id: "slow", kind: :slow_liveview, action: "orders.checkout"}
      units = ["orders.checkout", "members.add"]

      log = capture_log(fn -> assert {:ok, _} = explicit(c, units, [slow]) end)
      assert log =~ "[warning]"
      assert log =~ ~s(captured unit "members.add" has no rule with action "members.add")
      refute log =~ ~s(captured unit "orders.checkout")

      # An exception rule without an action applies to every unit.
      wildcard = %{id: "crash", kind: :liveview_exception}
      refute capture_log(fn -> assert {:ok, _} = explicit(c, units, [wildcard]) end) =~ "no rule"
    end

    test "a catalog entry point needs no alias, and an alias for its event overrides it", c do
      form = {"GoodBaseWeb.AccountUserFormComponent", "save"}
      assert {:ok, policy} = explicit(c, ["members.add"], [], %{})
      assert [{:all, settings}] = Policy.settings(policy)
      assert settings.aliases == %{form => "members.add"}
      assert Policy.captures(settings) == %{"members.add" => {"members.invite", 1}}

      log =
        capture_log(fn ->
          assert {:error, :invalid_policy} =
                   explicit(c, ["members.add"], [], %{form => "members.custom"})
        end)

      assert log =~ ~s(captured unit "members.add" has no page event)
    end

    test "the digest covers what the operator wrote, not the build's entry points", c do
      capture = %{"members.add" => [slow_ms: 750]}
      {:ok, before} = shorthand(c, capture)
      Features.publish!(sources: [{"members", Moved}], strict: true)
      {:ok, moved} = shorthand(c, capture)
      assert Policy.pin(moved) == Policy.pin(before)
      assert [{:all, %{aliases: aliases}}] = Policy.settings(moved)
      assert aliases == %{{inspect(CheckoutLive), "invite"} => "members.add"}
    end
  end

  describe "capture on the real members.add path" do
    setup :register_and_log_in_user

    setup %{user: user} do
      account = AccountsFixtures.account_fixture()
      AccountsFixtures.account_user_fixture(user, account, :admin)
      %{account: account}
    end

    for placed <- [:all, :listed] do
      @tag placed: placed
      test "slow_ms: 750 keeps a save of 750 ms and not one of 749 ms (#{placed})", c do
        c = start(c, %{"members.add" => [slow_ms: 750]})

        for us <- [749_000, 749_999] do
          save(c, :stop, us)
          assert incidents(c) == []
        end

        save(c, :stop, 750_000)
        assert [incident] = incidents(c)
        assert {incident.rule_id, incident.action} == {"slow.members.add", "members.add"}

        assert %{"name" => "members.invite", "outcome" => "success"} =
                 incident.evidence["operation"]

        assert incident.evidence["threshold_us"] == 750_000
      end

      @tag placed: placed
      test "exceptions only keeps a crash and not a slow save (#{placed})", c do
        c = start(c, %{"members.add" => [exceptions: true]})
        save(c, :stop, 5_000_000)
        assert incidents(c) == []

        save(c, :exception, 1_000_000)
        assert [incident] = incidents(c)
        assert {incident.rule_id, incident.action} == {"exception.members.add", "members.add"}
        assert %{"name" => "members.invite"} = incident.evidence["operation"]
      end

      @tag placed: placed
      test "slow only keeps no crash (#{placed})", c do
        c = start(c, %{"members.add" => [slow_ms: 250, exceptions: false]})
        save(c, :exception, 5_000_000)
        assert incidents(c) == []

        save(c, :stop, 250_000)
        assert [%{rule_id: "slow.members.add"}] = incidents(c)
      end
    end

    test "an exception rule without an action keeps a crash of any captured unit", c do
      rules = [%{id: "crash", kind: :liveview_exception}]

      settings = [
        accounts: :all,
        aliases: %{@place => "orders.checkout"},
        capture_units: ["members.add", "orders.checkout"],
        rules: rules
      ]

      c = start(c, settings)
      save(c, :exception, 1_000_000)

      assert [%{rule_id: "crash", action: "members.add"} = incident] = incidents(c)
      assert %{"name" => "members.invite"} = incident.evidence["operation"]
    end
  end

  describe "a connected page" do
    setup :register_and_log_in_user
    setup :boot

    test "keeps any captured LiveView's operation with its own name, revision and outcome", c do
      for outcome <- ~w(success accepted invalid rejected cancelled failed) do
        place(c, outcome)

        assert %{
                 "status" => "complete",
                 "name" => "orders.checkout",
                 "revision" => 2,
                 "outcome" => ^outcome
               } = latest(c)
      end
    end

    test "refuses nested, repeated and other people's operations", c do
      for as <- ~w(nested repeated) do
        place(c, as)
        assert latest(c) == %{"status" => "ambiguous"}
      end

      place(c, "foreign")
      assert latest(c) == nil
    end

    test "tells several captured units apart", c do
      member = AccountsFixtures.account_user_fixture(AccountsFixtures.user_fixture(), c.account)
      path = "/dashboard/accounts/#{c.account.slug}/users"

      {:ok, form, _} = live(c.conn, path <> "/new")
      render_submit(element(form, "#account-user-form"), %{"email" => "added@example.com"})
      assert %{"name" => "members.invite", "outcome" => "success"} = latest(c)

      {:ok, list, _} = live(c.conn, path)
      render_hook(list, "delete", %{"id" => member.id})
      assert %{"name" => "members.remove", "outcome" => "success"} = latest(c)

      place(c, "success")
      assert %{"name" => "orders.checkout"} = latest(c)
    end

    @tag capture_log: true
    test "stores a crash without the form value, error, SQL or person", c do
      Process.flag(:trap_exit, true)
      catch_exit(place(c, "crash"))
      settled(c)
      :sys.get_state(c.service)

      assert [%Incident{state: :sealed, action: "orders.checkout"} = incident] =
               Repo.all(Incident)

      assert %{"name" => "orders.checkout", "outcome" => "exception"} =
               incident.evidence["operation"]

      stored = inspect(incident, limit: :infinity, printable_limit: :infinity)

      for private <- ["private", c.user.email, c.user.id, "SELECT '", "CheckoutLive"],
          do: refute(stored =~ private)
    end
  end

  defp shorthand(c, capture),
    do: Policy.parse(Keyword.merge(c.fixture.policy, accounts: :all, capture: capture))

  defp explicit(c, units, rules, aliases \\ %{@place => "orders.checkout"}) do
    settings = [accounts: :all, aliases: aliases, capture_units: units, rules: rules]
    Policy.parse(Keyword.merge(c.fixture.policy, settings))
  end

  # Boots production with capture beside accounts: :all or in the account's own settings.
  defp start(c, settings) when is_list(settings), do: boot_with(c, settings)

  defp start(c, capture) do
    case c.placed do
      :all -> boot_with(c, accounts: :all, capture: capture)
      :listed -> boot_with(c, accounts: [%{id: c.account.id, capture: capture}])
    end
  end

  defp boot_with(c, settings) do
    {:ok, policy} = Policy.parse(Keyword.merge(c.fixture.policy, settings))
    assert [{_, %{rules: [_ | _]}}] = Policy.settings(policy)
    runtime = c.fixture.trigger.runtime_id
    started = Fixtures.start_production!(policy, runtime_id: runtime)
    Map.merge(c, Map.put(started, :grant, grant(c, policy, started.pin)))
  end

  # The form component's save, with the real invitation inside it. Only the page
  # event's duration is set by the test.
  defp save(c, phase, us) do
    member = Accounts.get_account_user(c.user, c.account)
    scope = %Scope{user: c.user, account: c.account, account_user: member}

    socket = %Socket{
      root_pid: self(),
      transport_pid: self(),
      view: GoodBaseWeb.AccountUsersLive,
      assigns: %{current_account: c.account, current_scope: scope}
    }

    meta = %{
      socket: socket,
      component: GoodBaseWeb.AccountUserFormComponent,
      event: "save",
      telemetry_span_context: make_ref()
    }

    emit(:start, %{}, meta)
    email = AccountsFixtures.unique_user_email()
    assert {:ok, _} = Accounts.invite_user_to_account(scope, email, [])
    emit(phase, %{duration: System.convert_time_unit(us, :microsecond, :native)}, meta)
  end

  defp emit(phase, measurements, meta) do
    event = [:phoenix, :live_component, :handle_event, phase]

    for %{id: Collector} = handler <- :telemetry.list_handlers(event),
        do: handler.function.(event, measurements, meta, handler.config)
  end

  defp incidents(c) do
    settled(c)
    :sys.get_state(c.service)
    Repo.all(from(i in Incident, where: i.account_id == ^c.account.id and i.state == :sealed))
  end

  defp grant(c, policy, pin) do
    [principal | _] = c.fixture.principals
    now = DateTime.utc_now()
    until = DateTime.add(now, 600)
    window = %{issued_at: DateTime.add(now, -60), until: until}
    principal = %{principal | account_id: c.account.id, expires_at: until, window: window}

    request = %{
      deployment: pin.deployment,
      operation: :observations,
      reason: :verification,
      runtime_id: c.fixture.trigger.runtime_id
    }

    {:ok, grant} =
      TenantGrant.read(policy, pin, TenantGrant.bind(request, principal), principal, now)

    grant
  end

  defp parse(c, aliases, units) do
    settings = [aliases: aliases, capture_units: units, rules: rules()]
    Policy.parse(Keyword.merge(c.fixture.policy, [accounts: :all] ++ settings))
  end

  defp rules, do: [%{id: "crash", kind: :liveview_exception, action: "orders.checkout"}]

  defp boot(c) do
    account = AccountsFixtures.account_fixture()
    AccountsFixtures.account_user_fixture(c.user, account, :admin)
    {:ok, policy} = parse(c, @aliases, @units)

    %{pin: pin, buffer: buffer, service: service} =
      Fixtures.start_production!(policy, runtime_id: c.fixture.trigger.runtime_id)

    [principal | _] = c.fixture.principals
    now = DateTime.utc_now()
    until = DateTime.add(now, 600)
    window = %{issued_at: DateTime.add(now, -60), until: until}
    principal = %{principal | account_id: account.id, expires_at: until, window: window}

    request = %{
      deployment: pin.deployment,
      operation: :observations,
      reason: :verification,
      runtime_id: c.fixture.trigger.runtime_id
    }

    bound = TenantGrant.bind(request, principal)
    {:ok, grant} = TenantGrant.read(policy, pin, bound, principal, now)
    %{account: account, buffer: buffer, service: service, grant: grant}
  end

  defp place(c, as) do
    session = %{"user" => c.user.id, "account" => c.account.id}
    {:ok, view, _} = live_isolated(c.conn, CheckoutLive, session: session)
    render_submit(element(view, "#order"), %{"note" => "private note", "as" => as})
  end

  # A read first moves every waiting event into the history.
  defp settled(c) do
    {:ok, _} = EventBuffer.list(c.buffer, c.grant)
    :sys.get_state(c.buffer)
  end

  defp latest(c) do
    state = settled(c)
    roots = state.rings[state.accounts[c.account.id]].roots
    (roots |> Map.values() |> Enum.max_by(& &1.start_us)).detail
  end
end
