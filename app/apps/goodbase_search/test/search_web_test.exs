defmodule GoodBase.SearchWebTest.CappedCustomers do
  @moduledoc false
  use GoodBase.Search.Resource, schema: GoodBase.SearchExample.Customer, name: :capped_customers

  import Ecto.Query

  field :name

  profile :command_palette do
    limit(1)
  end

  expose do
    command_palette(true)
  end

  def query(%{account: %{id: account_id}}),
    do: from(c in GoodBase.SearchExample.Customer, where: c.account_id == ^account_id)

  def path(customer), do: "/dashboard/customers/#{customer.id}"
end

defmodule GoodBase.SearchWebTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias GoodBase.SearchExample.{Cities, Customers, Data, Gate, ScopeHostLive}
  alias GoodBase.SearchWeb.{Components, Palette}
  alias GoodBase.SearchWebTest.CappedCustomers
  alias GoodBase.Views
  alias GoodBaseWeb.CommandPalette
  alias GoodBaseWeb.CommandPalette.Context

  setup :register_and_log_in_user

  setup %{user: user} do
    Data.create_tables()
    account = account_fixture(%{name: "Acme Corp"})
    account_user_fixture(user, account, :owner)
    other = account_fixture(%{name: "Globex"})
    account_user_fixture(user, other, :owner)
    on_exit(&Gate.disarm/0)

    Data.cities(account.id, [{7, 1, "New York"}, {8, 1, "Newark"}, {9, 2, "Toronto"}])

    Data.customers(account.id, [
      %{name: "Acme billing", email: "billing@acme.test", status: "open", tier: "enterprise"},
      %{name: "Beta billing", email: "ops@beta.test", status: "open", tier: "standard"},
      %{name: "Gamma billing", email: "ops@gamma.test", status: "closed", tier: "enterprise"},
      %{name: "Delta billing", email: "ops@delta.test", status: "open", tier: "enterprise"},
      %{name: "Acme Labs", email: "labs@acme.test", status: "open", tier: "standard"},
      %{name: "No page Corp", email: "acme@nopage.test", status: "open", tier: "standard"}
    ])

    Data.customers(other.id, [
      %{name: "Acme billing", email: "billing@globex.test", status: "open", tier: "enterprise"}
    ])

    %{
      account: account,
      scope: account_scope_fixture(user, account),
      other_scope: account_scope_fixture(user, other)
    }
  end

  defp form_path(account, query \\ ""),
    do: "/dashboard/accounts/#{account.slug}/search-example/form" <> query

  defp list_path(account, segment \\ "customers"),
    do: "/dashboard/accounts/#{account.slug}/search-example/#{segment}"

  defp doc(view), do: LazyHTML.from_fragment(render(view))

  defp attr(view, selector, name),
    do: view |> doc() |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp chosen(view, id), do: attr(view, "##{id}-values input", "value") -- [""]
  defp gen(view, id), do: hd(attr(view, "##{id}-search", "data-generation"))

  defp query(view, id, q),
    do: view |> element("##{id}-search") |> render_hook("query", %{"q" => q})

  defp select(view, id, option_id, generation \\ nil) do
    [q] = attr(view, "##{id}-search", "data-query")

    view
    |> element("##{id}-search")
    |> render_hook("select", %{"id" => option_id, "gen" => generation || gen(view, id), "q" => q})
  end

  defp held(point) do
    assert_receive {Gate, ^point, pid}, 2000
    pid
  end

  defp country(view, value) do
    view |> form("#place-form", place: %{country_id: value}) |> render_change()
  end

  defp customer_id(name) do
    query = from c in GoodBase.SearchExample.Customer, where: c.name == ^name, select: c.id
    GoodBase.Repo.one!(from q in query, limit: 1)
  end

  describe "highlight/1" do
    test "marks every range in escaped text and ignores ranges that split a character" do
      text = "😀<b>Acme</b> & acme"
      matches = [%{start: 18, end: 22}, %{start: 7, end: 11}, %{start: 8, end: 10}]
      html = render_component(&Components.highlight/1, text: text, matches: matches)

      assert html =~ "😀&lt;b&gt;<mark"

      assert ["Acme", "acme"] ==
               html
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("mark")
               |> Enum.map(&LazyHTML.text/1)

      refute html =~ "<b>"

      for invalid <- [[%{start: 1, end: 3}], [%{start: 20, end: 40}]] do
        unmarked =
          render_component(&Components.highlight/1, text: text, matches: invalid)
          |> LazyHTML.from_fragment()

        assert LazyHTML.query(unmarked, "mark") |> Enum.to_list() == []
        assert LazyHTML.text(unmarked) == text
      end
    end
  end

  describe "autocomplete" do
    test "resolves an existing value with the built-in defaults", %{conn: conn, account: account} do
      {:ok, view, _html} = live(conn, form_path(account, "?country_id=1&city_id=7"))
      render_async(view)

      assert chosen(view, "place_city_id") == ["7"]
      assert attr(view, "#place_city_id", "value") == ["New York"]
      assert attr(view, "#place_city_id", "placeholder") == ["Search cities"]

      query(view, "place_city_id", " n ")
      assert has_element?(view, "#place_city_id-prompt", "Type at least 2 characters")
      refute has_element?(view, "#place_city_id-option-0")

      query(view, "place_city_id", "new")
      render_async(view)
      assert has_element?(view, "#place_city_id-option-0[data-id='7']")
      assert has_element?(view, "#place_city_id-announcement", "2 results.")
      refute has_element?(view, "#place_city_id-listbox", "Toronto")
    end

    test "chooses only options of the current suggestions and notifies the form", %{
      conn: conn,
      account: account
    } do
      {:ok, view, _html} = live(conn, form_path(account))
      query(view, "place_customer_id", "acm")
      render_async(view)
      old = gen(view, "place_customer_id")
      labs = to_string(customer_id("Acme Labs"))
      assert has_element?(view, "#place_customer_id-listbox strong", "Acme Labs")

      Gate.arm([:customer_query])
      query(view, "place_customer_id", "acme l")
      pid = held(:customer_query)
      assert has_element?(view, "#place_customer_id-option-0[aria-disabled='true']")
      assert has_element?(view, "#place_customer_id-listbox[aria-busy='true']")
      select(view, "place_customer_id", labs, old)
      assert chosen(view, "place_customer_id") == []
      refute_push_event(view, "gb-search:changed", _)

      Gate.release(pid, :go)
      render_async(view)
      select(view, "place_customer_id", labs)
      assert chosen(view, "place_customer_id") == [labs]
      assert_push_event(view, "gb-search:changed", %{id: "place_customer_id"})
    end

    test "rejects a selection while the next query is debouncing and preserves a multi search", %{
      conn: conn,
      account: account
    } do
      {:ok, view, _html} = live(conn, form_path(account))
      id = "place_city_ids"
      query(view, id, "new")
      render_async(view)
      generation = gen(view, id)

      view
      |> element("#place_city_ids-search")
      |> render_hook("select", %{"id" => "7", "gen" => generation, "q" => "tor"})

      assert chosen(view, id) == []
      refute_push_event(view, "gb-search:changed", _)
      select(view, id, "7", generation)
      assert attr(view, "#place_city_ids", "value") == ["new"]
      select(view, id, "8", generation)
      assert chosen(view, id) == ["7", "8"]
    end

    test "restoring a removed chip rechecks the ID instead of reusing its label", %{
      conn: conn,
      account: account
    } do
      {:ok, view, _html} = live(conn, form_path(account, "?city_ids=7,8"))
      render_async(view)
      view |> element("#place_city_ids-search") |> render_hook("remove", %{"id" => "7"})
      view |> form("#place-form") |> render_change()
      assert chosen(view, "place_city_ids") == ["8"]

      Gate.arm([{:title, 7}])
      view |> element("#place-reset") |> render_click()
      pid = held({:title, 7})
      assert has_element?(view, "#place_city_ids-chip-7", "Loading…")
      Gate.release(pid, :go)
      render_async(view)
      assert has_element?(view, "#place_city_ids-chip-7", "New York")
    end

    test "custom slots receive the result, the chosen value and the query", %{
      conn: conn,
      account: account
    } do
      {:ok, view, _html} = live(conn, form_path(account))
      Gate.arm([:customer_query])
      query(view, "place_customer_id", "zzz")
      pid = held(:customer_query)
      assert has_element?(view, "#place_customer_id-loading", "Looking for “zzz”…")
      Gate.release(pid, :go)
      render_async(view)

      assert has_element?(view, "#place_customer_id-empty", "No customers matching “zzz”.")
      assert has_element?(view, "#create-customer[href='?name=zzz']")

      Gate.disarm()
      query(view, "place_customer_id", "labs")
      render_async(view)
      select(view, "place_customer_id", to_string(customer_id("Acme Labs")))
      assert has_element?(view, "#place_customer_id-current", "Acme Labs")
    end

    test "an unknown profile or invalid filter is an error, not a broader search", %{scope: scope} do
      html =
        render_component(GoodBase.SearchWeb.Picker,
          id: "bad",
          mode: :select,
          name: "bad",
          resources: [Cities],
          scope: scope,
          filters: %{country_id: "not a number"}
        )

      assert html =~ "This search can&#39;t run: invalid country_id."

      html =
        render_component(GoodBase.SearchWeb.Picker,
          id: "bad",
          mode: :select,
          name: "bad",
          resources: [Cities],
          scope: scope,
          profile: :missing
        )

      assert html =~ "This search uses an unknown profile."
    end

    test "a late response for an earlier country cannot clear the current city", %{
      conn: conn,
      account: account
    } do
      {:ok, view, _html} = live(conn, form_path(account, "?country_id=1&city_id=7"))
      render_async(view)
      Gate.arm([:query])

      country(view, "2")
      canada = held(:query)
      refute has_element?(view, "#place_city_id[value='New York']")
      country(view, "1")
      us = held(:query)

      Gate.release(us, :go)
      Gate.release(canada, :go)
      render_async(view)

      assert chosen(view, "place_city_id") == ["7"]
      assert attr(view, "#place_city_id", "value") == ["New York"]
      refute_push_event(view, "gb-search:changed", _)
    end

    test "a successful check clears a city the new country excludes, once", %{
      conn: conn,
      account: account
    } do
      {:ok, view, _html} = live(conn, form_path(account, "?country_id=1&city_id=7"))
      render_async(view)
      country(view, "2")
      render_async(view)

      assert chosen(view, "place_city_id") == []
      assert_push_event(view, "gb-search:changed", %{id: "place_city_id"})
      refute_push_event(view, "gb-search:changed", _)
    end

    @tag :capture_log
    test "a failed check keeps the city and offers a retry", %{conn: conn, account: account} do
      {:ok, view, _html} = live(conn, form_path(account, "?country_id=1&city_id=7"))
      render_async(view)
      Gate.arm([:query])
      country(view, "2")
      Gate.release(held(:query), :fail)
      render_async(view)

      assert chosen(view, "place_city_id") == ["7"]
      assert has_element?(view, "#place_city_id-unconfirmed", "couldn't be checked")
      assert has_element?(view, "#place_city_id-retry")
      refute_push_event(view, "gb-search:changed", _)
    end

    @tag :capture_log
    test "101 chips keep every ID until all batches succeed, then drop only confirmed absences",
         %{conn: conn, account: account} do
      GoodBase.TestEnv.put_env_on_exit(:goodbase_search, :limits, resolve_max: 60)
      Data.cities(account.id, for(id <- 10..101, do: {id, 1, "City #{id}"}))

      Data.cities(account.id, [
        {2, 1, "City 2"},
        {3, 1, "City 3"},
        {4, 1, "City 4"},
        {5, 1, "City 5"},
        {6, 1, "City 6"}
      ])

      ids = Enum.map(1..101, &to_string/1)
      Gate.arm([{:title, 2}, {:title, 101}])
      {:ok, view, _html} = live(conn, form_path(account, "?city_ids=" <> Enum.join(ids, ",")))

      first = held({:title, 2})
      second = held({:title, 101})
      Gate.release(second, :fail)
      Gate.release(first, :go)
      render_async(view)

      assert chosen(view, "place_city_ids") == ids
      assert has_element?(view, "#place_city_ids-retry")
      refute_push_event(view, "gb-search:changed", _)

      view |> element("#place_city_ids-retry") |> render_click()
      first = held({:title, 2})
      second = held({:title, 101})
      Gate.release(second, :go)
      Gate.release(first, :go)
      render_async(view)

      assert chosen(view, "place_city_ids") == tl(ids)
      refute has_element?(view, "#place_city_ids-retry")
      assert_push_event(view, "gb-search:changed", %{id: "place_city_ids"})
      refute_push_event(view, "gb-search:changed", _)
    end

    test "multiple chips submit IDs, honour the maximum, clear and follow a parent reset", %{
      conn: conn,
      account: account
    } do
      {:ok, view, _html} = live(conn, form_path(account, "?city_ids=7,8"))
      render_async(view)
      assert chosen(view, "place_city_ids") == ["7", "8"]
      assert has_element?(view, "#place_city_ids-chip-8", "Newark")

      view |> element("#place_city_ids-search") |> render_hook("remove_last", %{})
      assert chosen(view, "place_city_ids") == ["7"]
      view |> form("#place-form") |> render_change()
      view |> element("#place_city_ids-search") |> render_hook("clear", %{})
      assert chosen(view, "place_city_ids") == []
      assert attr(view, "#place_city_ids-values input", "value") == [""]
      view |> form("#place-form") |> render_submit()

      assert %{"city_ids" => [""]} =
               Jason.decode!(
                 view
                 |> element("#place-saved")
                 |> render()
                 |> LazyHTML.from_fragment()
                 |> LazyHTML.text()
               )

      view |> element("#place-reset") |> render_click()
      render_async(view)
      assert chosen(view, "place_city_ids") == ["7", "8"]

      query(view, "place_member_ids", "billing")
      render_async(view)

      for name <- ["Acme billing", "Beta billing", "Gamma billing", "Delta billing"] do
        select(view, "place_member_ids", to_string(customer_id(name)))
      end

      query(view, "place_member_ids", "acme")
      render_async(view)
      select(view, "place_member_ids", to_string(customer_id("Acme Labs")))
      select(view, "place_member_ids", to_string(customer_id("No page Corp")))
      assert length(chosen(view, "place_member_ids")) == 5
      assert has_element?(view, "#place_member_ids-notice", "You can choose up to 5.")
    end

    test "changing the profile or resource hides labels until the same ID resolves again", %{
      conn: conn,
      scope: scope
    } do
      {:ok, view, _html} = live_isolated(conn, ScopeHostLive, session: %{"scopes" => [scope]})
      render_async(view)
      Gate.arm([:query, :customer_query])

      for {resource, point} <- [{Cities, :query}, {Customers, :customer_query}] do
        assert has_element?(view, "#host-cities-chip-7", "New York")

        Phoenix.LiveView.send_update(view.pid, GoodBase.SearchWeb.Picker,
          id: "host-cities",
          name: "cities",
          resources: [resource],
          profile: :listing,
          multiple: true,
          value: ["7"]
        )

        pid = held(point)
        assert has_element?(view, "#host-cities-chip-7", "Loading…")
        Gate.release(pid, :go)
        render_async(view)
      end

      refute has_element?(view, "#host-cities-chip-7", "New York")
    end

    test "a scope change hides titles from the old scope until the new one confirms", %{
      conn: conn,
      scope: scope,
      other_scope: other
    } do
      {:ok, view, _html} =
        live_isolated(conn, ScopeHostLive, session: %{"scopes" => [scope, other]})

      render_async(view)
      assert has_element?(view, "#host-cities-chip-7", "New York")

      Gate.arm([:query])
      render_hook(view, "switch", %{})
      pid = held(:query)
      refute has_element?(view, "#host-cities-chip-7", "New York")
      assert has_element?(view, "#host-cities-chip-7", "Loading…")
      Gate.release(pid, :go)
      render_async(view)
      assert chosen(view, "host-cities") == []
    end
  end

  describe "listing search" do
    defp rows(view), do: attr(view, "#customers tr", "id")

    defp visit(conn, path) do
      case live(conn, path) do
        {:ok, view, _html} -> view
        {:error, {:live_redirect, %{to: to}}} -> visit(conn, to)
      end
    end

    defp ids(names), do: Enum.map(names, &"customer-#{customer_id(&1)}")

    defp patched_query(view) do
      view
      |> assert_patch()
      |> URI.parse()
      |> Map.get(:query)
      |> Kernel.||("")
      |> URI.decode_query()
    end

    test "a saved view reopens with its term, filters and order", %{
      conn: conn,
      account: account,
      scope: scope
    } do
      {:ok, saved} =
        Views.create_view(scope, "search_example_customers", %{
          "name" => "Enterprise billing issues",
          "owner" => "personal",
          "filters" => %{"q" => "billing", "status" => "eq.open", "tier" => "eq.enterprise"},
          "columns" => ~w(name email status tier),
          "sort" => "newest.desc"
        })

      view = visit(conn, list_path(account) <> "?view=#{saved.id}")
      assert rows(view) == ids(["Delta billing", "Acme billing"])
      assert attr(view, "#customer-search", "value") == ["billing"]
      refute has_element?(view, "#customers-view-bar-modified")

      send(view.pid, {:livefilter, :updated, %{}})
      assert patched_query(view) == %{"view" => saved.id, "edited" => "1", "q" => "billing"}
      assert rows(view) == ids(["Delta billing", "Gamma billing", "Beta billing"])
      assert has_element?(view, "#customers-next")

      render_hook(view, "reset_view", %{})
      assert patched_query(view) == %{"view" => saved.id}
    end

    test "typing keeps filters, drops the page and Back's URL keeps its page", %{
      conn: conn,
      account: account
    } do
      view = visit(conn, list_path(account) <> "?status=eq.open&q=a&page=2")
      assert has_element?(view, "#customers-page-number", "Page 2")

      view |> element("#customer-search-form") |> render_change(%{"q" => "billing"})
      assert patched_query(view) == %{"edited" => "1", "status" => "eq.open", "q" => "billing"}
      assert has_element?(view, "#customers-page-number", "Page 1")

      view |> element("#customer-search-form") |> render_change(%{"q" => " "})
      assert patched_query(view) == %{"edited" => "1", "status" => "eq.open"}

      render_hook(view, "reset_view", %{})
      assert patched_query(view) == %{}
    end

    test "terms count characters: 201 wide characters and 500 run, 501 is refused", %{
      conn: conn,
      account: account
    } do
      wide = String.duplicate("界", 201)
      view = visit(conn, list_path(account) <> "?" <> URI.encode_query(%{q: wide}))
      refute has_element?(view, "#customer-search-error-0")
      assert rows(view) == []

      view = visit(conn, list_path(account) <> "?q=" <> String.duplicate("b", 500))
      refute has_element?(view, "#customer-search-error-0")

      for segment <- ["customers", "unsaved-customers"] do
        view = visit(conn, list_path(account, segment) <> "?q=" <> String.duplicate("b", 501))

        assert has_element?(view, "#customer-search-error-0", "at most 500 characters")
        assert rows(view) == []
      end
    end

    test "without saving text, the term stays in the URL but out of the view", %{
      conn: conn,
      account: account,
      scope: scope
    } do
      view = visit(conn, list_path(account, "unsaved-customers") <> "?q=billing")
      refute has_element?(view, "#customers-view-bar-modified")
      send(view.pid, {:livefilter, :updated, %{"status" => "eq.closed"}})
      assert patched_query(view) == %{"edited" => "1", "status" => "eq.closed", "q" => "billing"}
      assert rows(view) == ids(["Gamma billing"])

      render_hook(view, "open_save_as", %{})
      view |> form("#save-view-form", %{"view" => %{"name" => "Closed"}}) |> render_submit()
      {:ok, %{personal: [saved]}} = Views.list_views(scope, "search_example_customers_unsaved")
      assert saved.filters == %{"status" => "eq.closed"}
    end

    test "resource_search navigates to a visible record's path only", %{
      conn: conn,
      account: account
    } do
      view = visit(conn, list_path(account))
      query(view, "customer-jump", "acme")
      render_async(view)
      refute has_element?(view, "#customer-jump-listbox", "No page Corp")
      labs = customer_id("Acme Labs")

      assert {:error, {:live_redirect, %{to: "/dashboard/customers/" <> id}}} =
               select(view, "customer-jump", "customers:#{labs}")

      assert id == to_string(labs)
    end
  end

  describe "command palette" do
    setup do
      GoodBase.TestEnv.put_env_on_exit(:goodbase_search, :resources, [Customers])
    end

    test "registers one provider that lists exposed records with internal paths", %{scope: scope} do
      assert Palette in CommandPalette.providers()
      commands = Palette.search("acme", %Context{scope: scope, account: scope.account})

      assert Enum.map(commands, & &1.title) |> Enum.sort() == ["Acme Labs", "Acme billing"]

      assert Enum.all?(
               commands,
               &(&1.group == "Customers" and &1.navigate =~ "/dashboard/customers/")
             )

      assert Enum.uniq_by(commands, & &1.id) == commands
      assert Enum.all?(commands, &CommandPalette.Command.valid?/1)
      refute Enum.any?(commands, &(&1.title == "No page Corp"))
    end

    test "sizes the request to the one eligible resource's palette cap", %{scope: scope} do
      GoodBase.TestEnv.put_env_on_exit(:goodbase_search, :resources, [Cities, CappedCustomers])
      commands = Palette.search("acme", %Context{scope: scope, account: scope.account})

      assert [%{group: "Capped customers", title: "Acme " <> _}] = commands
    end

    test "honours the server budget even when the palette allows more", %{scope: scope} do
      GoodBase.TestEnv.put_env_on_exit(:goodbase_search, :limits,
        search_default: 1,
        search_max: 1
      )

      assert [_] = Palette.search("acme", %Context{scope: scope, account: scope.account})
    end
  end
end
