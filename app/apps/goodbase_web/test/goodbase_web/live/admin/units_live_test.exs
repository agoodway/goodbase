defmodule GoodBaseWeb.Admin.UnitsLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GoodBase.Features
  alias GoodBase.Features.Results

  @commit String.duplicate("3e", 20)
  @goodbase String.duplicate("4d", 20)
  @moduletag :tmp_dir

  defmodule Shop do
    @behaviour GoodBase.Features.Source

    @impl true
    def feature do
      %{
        id: "shop",
        units: [
          %{
            id: "shop.checkout",
            name: "Place an order",
            operations: ["shop.checkout", "shop.ledger"],
            routes: ["/dashboard/accounts/:account_slug/checkout"],
            outcomes: %{
              success: "the order belongs to the account",
              invalid: "the account's orders are unchanged"
            }
          },
          %{
            id: "shop.refund",
            name: "Refund an order",
            operations: ["shop.refund"],
            outcomes: %{success: "the order is refunded"}
          }
        ]
      }
    end
  end

  defmodule ShopApi do
    @behaviour GoodBase.Features.Source

    @impl true
    def feature do
      %{
        id: "shop_api",
        units: [
          %{
            id: "shop_api.checkout",
            name: "Place an order over the API",
            operations: ["shop.checkout"],
            outcomes: %{success: "the order belongs to the account"}
          },
          %{
            id: "shop_api.ledger",
            name: "Read the ledger",
            operations: ["shop.ledger"],
            outcomes: %{success: "nothing changes"}
          }
        ]
      }
    end
  end

  defmodule Crm do
    @behaviour GoodBase.Features.Source

    @impl true
    def feature do
      %{
        id: "goodbase.crm.contacts",
        units: [
          %{
            id: "goodbase.crm.contacts.create",
            name: "Add a contact",
            operations: ["goodbase.crm.contacts.create"],
            outcomes: %{
              success: "the contact belongs to the account",
              invalid: "the account's contacts are unchanged",
              rejected: "the account's contacts are unchanged"
            }
          }
        ]
      }
    end
  end

  # 30 operations, so with Shop's 3 the plugin's last unit is past the limit of 32.
  defmodule Bulk do
    @behaviour GoodBase.Features.Source

    @impl true
    def feature do
      %{
        id: "acme.bulk",
        units: [
          %{
            id: "acme.bulk.all",
            name: "Run every step",
            operations: for(i <- 1..29, do: "acme.bulk.step#{i}"),
            outcomes: %{success: "every step ran"}
          },
          %{
            id: "acme.bulk.late",
            name: "Send late",
            operations: ["acme.bulk.late"],
            outcomes: %{success: "it is sent"}
          }
        ]
      }
    end
  end

  # Answers with whatever the test put in the application env, and tells the
  # test which window it was asked for.
  defmodule Counts do
    @behaviour GoodBase.Features.Counts

    @impl true
    def counts(keys, window) do
      {pid, answer} = Application.fetch_env!(:goodbase_web, __MODULE__)
      send(pid, {:counts, keys, window})

      case answer do
        {:ok, by_key} -> {:ok, Map.new(keys, &{&1, Map.get(by_key, &1, idle())})}
        error -> error
      end
    end

    def idle,
      do: %{buckets: [], p95_us: nil, minutes: %{recorded: 0, not_recorded: 60, no_collector: 0}}
  end

  setup %{tmp_dir: root} do
    Features.publish!(sources: [{"test", Shop}], strict: true, counts: Counts)
    on_exit(fn -> Features.publish!() end)

    for name <- ~w(RELEASE_ROOT GOODBASE_DEPLOY_REVISION) do
      old = System.get_env(name)
      on_exit(fn -> if old, do: System.put_env(name, old), else: System.delete_env(name) end)
    end

    System.put_env("RELEASE_ROOT", root)
    System.put_env("GOODBASE_DEPLOY_REVISION", @commit)
    counts({:ok, %{}})
    %{dir: Path.join(root, "unit_results")}
  end

  defp counts(answer),
    do: GoodBase.TestEnv.put_env_on_exit(:goodbase_web, Counts, {self(), answer})

  defp results(dir, results, partial \\ false, plugins \\ []) do
    Results.write!(dir, %{
      commit: @commit,
      run_at: ~U[2026-12-26 12:00:00Z],
      partial: partial,
      plugins: plugins,
      results: results
    })
  end

  defp with_crm(extra \\ []) do
    crm = {"plugin goodbase.crm feature_source contacts", Crm, %{id: "goodbase.crm", app: :crm}}
    Features.publish!(sources: [{"test", Shop}, crm | extra], strict: true, counts: Counts)
  end

  defp crm(state, commit \\ @goodbase),
    do: %{id: "goodbase.crm", state: state, goodbase_commit: commit, fingerprint: nil}

  defp shipped(outcome, status \\ :passed),
    do: %{
      unit: "goodbase.crm.contacts.create",
      outcome: outcome,
      status: status,
      queries: 19,
      budget: 21,
      plugin: "goodbase.crm",
      goodbase_commit: @goodbase
    }

  defp contact(conn) do
    {:ok, view, _} = live(conn, "/admin/units/goodbase.crm.contacts.create")
    _ = render_async(view)
    view
  end

  defp passed(unit, outcome, queries \\ 9),
    do: %{unit: unit, outcome: outcome, status: :passed, queries: queries, budget: 15}

  defp tested(dir) do
    results(dir, [
      passed("shop.checkout", :success, 12),
      passed("shop.checkout", :invalid),
      passed("shop.refund", :success)
    ])
  end

  # A bucket `ago` minutes before the window ends.
  defp bucket(ago, outcomes, build \\ "build-a", coverage \\ :complete) do
    to = DateTime.add(%{DateTime.utc_now() | second: 0, microsecond: {0, 0}}, -60)
    %{at: DateTime.add(to, -ago * 60), build_id: build, coverage: coverage, outcomes: outcomes}
  end

  defp op(buckets, minutes \\ %{recorded: 60, not_recorded: 0, no_collector: 0}, p95 \\ 16_384) do
    complete =
      minutes.not_recorded + minutes.no_collector == 0 and
        Enum.all?(buckets, &(&1.coverage == :complete))

    %{
      buckets: buckets,
      p95_us: p95,
      minutes: minutes,
      answers: %{recorded: minutes.recorded > 0, complete: complete, comparable: complete}
    }
  end

  defp checkout(op), do: {:ok, %{{"shop.checkout", 1} => op}}

  defp text(view, selector), do: view |> element(selector) |> render() |> strip()

  defp strip(html),
    do:
      html
      |> String.replace("<", " <")
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")

  defp show(conn, query \\ "") do
    {:ok, view, _} = live(conn, "/admin/units/shop.checkout" <> query)
    _ = render_async(view)
    view
  end

  test "signed-out people log in and ordinary users get a 404", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/units")

    %{conn: conn} = register_and_log_in_user(%{conn: conn})
    assert_error_sent 404, fn -> get(conn, ~p"/admin/units") end
    assert_error_sent 404, fn -> get(conn, ~p"/admin/units/shop.checkout") end
  end

  describe "superadmin" do
    setup :register_and_log_in_superadmin

    test "the list answers tested and working separately, and loads counts after rendering",
         %{conn: conn, dir: dir} do
      tested(dir)

      counts(
        checkout(
          op([bucket(30, %{success: 304, invalid: 76}), bucket(5, %{failed: 4}, "build-b")])
        )
      )

      {:ok, view, html} = live(conn, ~p"/admin/units")
      assert html =~ "Loading"
      assert has_element?(view, "#admin-nav-units[aria-current=page]")
      render_async(view)

      assert_received {:counts, keys, window}
      assert Enum.sort(keys) == [{"shop.checkout", 1}, {"shop.refund", 1}]
      assert DateTime.diff(window.to, window.from) == 3600

      assert text(view, "#unit-tested-shop\\.checkout") == "Tested 2 of 2 outcomes passed"
      assert text(view, "#unit-working-shop\\.checkout") == "4 failures in 384 attempts"
      assert text(view, "#unit-working-shop\\.refund") == "Not recorded"
      assert text(view, "#units-results") =~ "full run on commit 3e3e3e3 at 2026-12-26 12:00 UTC"
      assert has_element?(view, "#unit-link-shop\\.checkout[href='/admin/units/shop.checkout']")
    end

    test "a commit without results says so once and marks no unit as failing", %{conn: conn} do
      counts(checkout(op([bucket(10, %{success: 33, invalid: 9})])))
      {:ok, view, _} = live(conn, ~p"/admin/units")
      render_async(view)

      assert text(view, "#units-results") =~ "No test results for commit 3e3e3e3"
      assert text(view, "#unit-tested-shop\\.checkout") == "No results"
      assert text(view, "#unit-working-shop\\.checkout") == "No failures in 42 attempts"

      view = show(conn)
      assert text(view, "#unit-tested") =~ "No test results for commit 3e3e3e3"
      assert text(view, "#outcome-test-success") == "No results"
      assert text(view, "#unit-queries") == "Not measured"
      assert text(view, "#unit-working-title") == "0 failures in 42 attempts"
      refute has_element?(view, "#unit-outcomes .status-badge-error")
    end

    test "without a deployed commit or with a corrupt file, the page still renders", %{
      conn: conn,
      dir: dir
    } do
      System.delete_env("GOODBASE_DEPLOY_REVISION")
      {:ok, view, _} = live(conn, ~p"/admin/units")
      assert text(view, "#units-results") =~ "No deployed commit"

      System.put_env("GOODBASE_DEPLOY_REVISION", @commit)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, @commit <> ".json"), "{")
      {:ok, view, _} = live(conn, ~p"/admin/units")
      assert text(view, "#units-results") =~ "can't be read"
      assert text(view, "#unit-tested-shop\\.checkout") == "No results"
    end

    test "an outcome production records but no test covers shows as not tested", %{
      conn: conn,
      dir: dir
    } do
      tested(dir)
      counts(checkout(op([bucket(20, %{success: 304, invalid: 76, rejected: 4})])))
      view = show(conn)

      assert text(view, "#unit-tested-title") == "2 of 3 outcomes tested"
      assert text(view, "#unit-tested") =~ "Rejected happens in production, but no test checks"
      assert text(view, "#outcome-test-rejected") == "Not tested The unit doesn't declare it"

      assert text(view, "#outcome-test-success") ==
               "Tested Passed on this commit, 12 of 15 queries"

      assert text(view, "#outcome-count-success") == "304"
      assert text(view, "#unit-working-title") == "0 failures in 384 attempts"

      assert text(view, "#unit-unseen") ==
               "Accepted, cancelled, failed, unknown and exception: none recorded. Production counts every shop.checkout call, from any caller."

      assert text(view, "#unit-queries") == "12 of 15"
      assert text(view, "#unit-p95") == "≤ 16.4 ms"
      assert text(view, "#unit-minutes") == "60 of 60"
      assert text(view, "#unit-routes") =~ "/dashboard/accounts/:account_slug/checkout"
      refute has_element?(view, "#outcome-rejected .status-badge-primary")

      {:ok, list, _} = live(conn, ~p"/admin/units")
      render_async(list)
      assert text(list, "#unit-tested-shop\\.checkout") == "1 not tested 2 of 3 outcomes passed"
    end

    test "every outcome tested is the clean case", %{conn: conn, dir: dir} do
      results(dir, [
        %{passed("shop.checkout", :success, 12) | budget: nil},
        passed("shop.checkout", :invalid)
      ])

      counts(checkout(op([bucket(20, %{success: 304, invalid: 76})])))
      view = show(conn)

      assert text(view, "#unit-tested") =~ "2 of 2 outcomes tested Both passed on this commit."
      assert text(view, "#outcome-test-success") == "Tested Passed on this commit, 12 queries"
      assert text(view, "#unit-queries") == "12"
      assert text(view, "#unit-working") =~ "Every minute of the last 60 minutes was recorded."
    end

    test "missing minutes make counts a minimum and never claim health", %{conn: conn, dir: dir} do
      tested(dir)

      counts(
        checkout(
          op(
            [bucket(40, %{success: 243, invalid: 61}, "build-a", :partial)],
            %{recorded: 48, not_recorded: 0, no_collector: 12}
          )
        )
      )

      view = show(conn)
      assert text(view, "#unit-working-title") == "Incomplete: 12 of 60 minutes missing"

      assert text(view, "#unit-working") =~
               "No failures in the minutes recorded. The rest is unknown."

      assert text(view, "#outcome-count-success") == "At least 243"
      assert text(view, "#unit-minutes") == "48 of 60"
      assert text(view, "#unit-unseen") =~ "none in the recorded minutes"
      assert text(view, "#unit-failures-chart") =~ "No failures in the recorded minutes."
      assert text(view, "#unit-chart-gaps") =~ "12 of 60 minutes weren't recorded"

      # A partial minute is still counted as recorded, so coverage decides.
      counts(checkout(op([bucket(40, %{success: 5}, "build-a", :partial)])))
      view = show(conn)
      assert text(view, "#unit-working-title") == "Incomplete: Some minutes were partly recorded"
      assert text(view, "#outcome-count-success") == "At least 5"
    end

    test "failures say when they began and on which build", %{conn: conn, dir: dir} do
      tested(dir)

      counts(
        checkout(
          op([
            bucket(50, %{success: 40}, "build-a"),
            bucket(20, %{success: 10}, "build-b"),
            bucket(15, %{success: 2, failed: 3, exception: 1}, "build-b"),
            bucket(14, %{failed: 6}, "build-b")
          ])
        )
      )

      view = show(conn)
      began = bucket(15, %{}).at
      assert text(view, "#unit-working-title") == "10 failures in 62 attempts"

      assert text(view, "#unit-working") =~
               "Failures began at #{Calendar.strftime(began, "%Y-%m-%d %H:%M")} UTC on build build-b."

      assert text(view, "#build-build-a") =~ "40 0 —"
      assert text(view, "#build-build-b") =~ "22 10"
      assert text(view, "#outcome-test-failed") == "Fault Faults need no test"
      assert text(view, "#outcome-count-failed") == "9"
      assert text(view, "#outcome-count-exception") == "1"
      refute has_element?(view, "#outcome-failed .status-badge-primary")

      {:ok, list, _} = live(conn, ~p"/admin/units")
      render_async(list)
      assert text(list, "#unit-tested-shop\\.checkout") == "Tested 2 of 2 outcomes passed"
      assert text(list, "#unit-working-shop\\.checkout") == "10 failures in 62 attempts"
    end

    test "without expected nodes, the first failure is only the first recorded", %{conn: conn} do
      failing = op([bucket(50, %{success: 40}), bucket(15, %{failed: 3}, "build-b")])
      at = Calendar.strftime(bucket(15, %{}).at, "%Y-%m-%d %H:%M")

      counts(checkout(failing))

      assert text(show(conn), "#unit-working") ==
               "Is it working? 3 failures in 43 attempts Failures began at #{at} UTC on build build-b."

      counts(checkout(put_in(failing.answers.complete, :unknown)))

      assert text(show(conn), "#unit-working") ==
               "Is it working? 3 failures in 43 attempts The first recorded failure was at #{at} UTC on build build-b."
    end

    test "with missing or doubtful minutes, the first failure is only the first recorded",
         %{conn: conn} do
      gaps = %{recorded: 48, not_recorded: 0, no_collector: 12}
      counts(checkout(op([bucket(15, %{failed: 3}, "build-b", :partial)], gaps)))
      working = conn |> show() |> text("#unit-working")
      assert working =~ "The first recorded failure was at"
      assert working =~ "12 of 60 minutes missing, so the counts are minimums."
      refute working =~ "began"

      counts(checkout(op([bucket(15, %{failed: 3}, "build-b", :unknown)])))
      working = conn |> show() |> text("#unit-working")
      assert working =~ "About 3 failures"
      assert working =~ "Counts may be too high or too low."
      refute working =~ "minimums"
    end

    test "failures already under way when the window starts point to a longer window",
         %{conn: conn, dir: dir} do
      tested(dir)
      counts(checkout(op([bucket(60, %{failed: 2}, "build-c")])))
      view = show(conn)

      assert text(view, "#unit-working") =~
               "when the window starts, on build build-c. Choose a longer window"
    end

    test "a longer window asks for at most a day, in coarser buckets", %{conn: conn} do
      _ = show(conn, "?window=24h")
      assert_received {:counts, [{"shop.checkout", 1}, {"shop.ledger", 1}], window}
      assert DateTime.diff(window.to, window.from) == 86_400
      assert window.bucket_seconds == 3600

      _ = show(conn, "?window=7d")
      assert_received {:counts, _, window}
      assert DateTime.diff(window.to, window.from) == 3600
      assert window.bucket_seconds == 60
    end

    test "p95 above the histogram and no timed calls read plainly", %{conn: conn} do
      counts(
        checkout(
          op(
            [bucket(5, %{success: 1})],
            %{recorded: 60, not_recorded: 0, no_collector: 0},
            :overflow
          )
        )
      )

      assert text(show(conn), "#unit-p95") == "Above the top bucket"

      counts(
        checkout(op([bucket(5, %{})], %{recorded: 60, not_recorded: 0, no_collector: 0}, nil))
      )

      view = show(conn)
      assert text(view, "#unit-p95") == "No timed calls"
      assert text(view, "#unit-working-title") == "No calls"
    end

    test "with Observability off the page shows tests and how to turn it on", %{
      conn: conn,
      dir: dir
    } do
      tested(dir)
      counts({:error, :not_configured})

      Features.publish!(
        sources: [{"test", Shop}, {"test", ShopApi}],
        strict: true,
        counts: nil
      )

      {:ok, view, _} = live(conn, ~p"/admin/units")
      render_async(view)
      assert text(view, "#units-counts") =~ "mix goodbase.observability.setup"
      assert text(view, "#units-counts") =~ "Turn it on in a release with a shared database"
      assert text(view, "#unit-tested-shop\\.checkout") =~ "Tested"
      assert text(view, "#unit-working-shop\\.checkout") == "Off"
      refute_received {:counts, _, _}

      view = show(conn)
      assert text(view, "#unit-working-title") == "Observability is off"
      refute has_element?(view, "#unit-shared")
      assert text(view, "#outcome-test-success") =~ "Tested"
      assert text(view, "#outcome-count-success") == "—"
    end

    test "unavailable counts leave tests readable", %{conn: conn, dir: dir} do
      tested(dir)
      counts({:error, :unavailable})

      {:ok, view, _} = live(conn, ~p"/admin/units")
      render_async(view)
      assert text(view, "#units-counts") =~ "Production counts are unavailable"
      assert text(view, "#unit-working-shop\\.checkout") == "Unavailable"

      view = show(conn)
      assert text(view, "#unit-working-title") == "Counts unavailable"
      assert text(view, "#outcome-test-success") =~ "Tested"

      counts(checkout(op([bucket(5, %{success: 7})])))
      view |> element("#unit-refresh") |> render_click()
      render_async(view)
      assert text(view, "#unit-working-title") == "0 failures in 7 attempts"
    end

    test "a partial run never counts as a full one", %{conn: conn, dir: dir} do
      results(dir, [passed("shop.checkout", :success)], true)
      view = show(conn)

      assert text(view, "#unit-tested-title") == "Partial run: 1 of 2 outcomes tested"
      assert text(view, "#outcome-test-invalid") == "Not run The partial run skipped it"
      assert text(view, "#unit-results-partial") =~ "Partial test run"
    end

    test "a missing test and a failed test are told apart", %{conn: conn, dir: dir} do
      results(dir, [
        %{unit: "shop.checkout", outcome: :success, status: :failed, queries: 20, budget: 15}
      ])

      view = show(conn)

      assert text(view, "#unit-tested-title") == "1 of 2 outcomes failed"

      assert text(view, "#outcome-test-success") ==
               "Failed Failed on this commit, 20 of 15 queries"

      assert text(view, "#outcome-test-invalid") == "Not tested No test is tagged with it"
    end

    test "an operation that isn't observed is never queried", %{conn: conn} do
      Features.publish!(
        sources: [{"test", Shop}],
        strict: true,
        counts: Counts,
        observe: %{"shop.checkout" => false}
      )

      view = show(conn)

      assert text(view, "#unit-working-title") == "Not observed"
      assert text(view, "#operation-shop\\.ledger") =~ "shop.ledger"
      assert_received {:counts, [{"shop.ledger", 1}], _}
    end

    test "counts shared with another unit's first operation name and link that unit", %{
      conn: conn
    } do
      refute has_element?(show(conn), "#unit-shared")

      Features.publish!(
        sources: [{"test", Shop}, {"test", ShopApi}],
        strict: true,
        counts: Counts
      )

      view = show(conn)

      assert view
             |> element("#unit-shared")
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.text()
             |> String.trim() ==
               "shop.checkout is also the first operation of Place an order over the API, so these counts include its calls."

      assert has_element?(
               view,
               "a#unit-shared-shop_api\\.checkout[href='/admin/units/shop_api.checkout']"
             )

      # shop.ledger is only a later operation of shop.checkout, so it isn't shared.
      refute has_element?(view, "#unit-shared-shop_api\\.ledger")

      {:ok, api, _} = live(conn, ~p"/admin/units/shop_api.checkout")
      _ = render_async(api)
      assert has_element?(api, "a#unit-shared-shop\\.checkout[href='/admin/units/shop.checkout']")
    end

    test "an outcome only a sharing unit declares asks this unit for no test", %{
      conn: conn,
      dir: dir
    } do
      Features.publish!(
        sources: [{"test", Shop}, {"test", ShopApi}],
        strict: true,
        counts: Counts
      )

      results(dir, [passed("shop_api.checkout", :success)])
      counts(checkout(op([bucket(20, %{success: 9, invalid: 5})])))

      {:ok, view, _} = live(conn, ~p"/admin/units/shop_api.checkout")
      render_async(view)
      assert text(view, "#unit-tested-title") == "1 of 1 outcome tested"
      assert text(view, "#outcome-count-invalid") == "5"

      assert text(view, "#outcome-test-invalid") ==
               "Shared Place an order declares it. This unit doesn't"

      # Neither unit declares rejected, so it still asks for a test.
      counts(checkout(op([bucket(20, %{success: 9, invalid: 5, rejected: 2})])))
      {:ok, list, _} = live(conn, ~p"/admin/units")
      render_async(list)
      assert text(list, "#unit-tested-shop_api\\.checkout") =~ "1 not tested"
    end

    test "a plugin's shipped results read Tested by plugin, never green, and name their Goodbase commit",
         %{conn: conn, dir: dir} do
      with_crm()

      results(dir, [shipped(:success), shipped(:invalid), shipped(:rejected)], false, [
        crm(:matched)
      ])

      counts({:ok, %{{"goodbase.crm.contacts.create", 1} => op([bucket(9, %{success: 218})])}})
      view = contact(conn)

      assert text(view, "#unit-owner") == "From the plugin goodbase.crm"
      assert text(view, "#unit-tested-title") == "3 of 3 outcomes tested by the plugin"

      assert text(view, "#unit-tested") =~
               "The plugin's tests ran against Goodbase 4d4d4d4. This product may run a different commit."

      assert text(view, "#outcome-test-success") == "Tested by plugin"
      refute has_element?(view, "#unit-outcomes .status-badge-primary")
      refute has_element?(view, "#unit-plugin-results")
      # Query counts come only from this product's tests.
      assert text(view, "#unit-queries") == "Not measured"
      assert text(view, "#outcome-count-success") == "218"

      {:ok, list, _} = live(conn, ~p"/admin/units")

      assert text(list, "#unit-tested-goodbase\\.crm\\.contacts\\.create") ==
               "Tested by plugin 3 of 3 outcomes passed"

      assert text(list, "#unit-goodbase\\.crm\\.contacts\\.create") =~
               "From the plugin goodbase.crm"

      refute text(list, "#unit-shop\\.checkout") =~ "From the plugin"
      refute has_element?(list, "#units-plugin-goodbase\\.crm")

      # The product's own test of one outcome replaces the plugin's, and only it is green.
      own = %{passed("goodbase.crm.contacts.create", :rejected, 7) | budget: 9}

      results(dir, [own, shipped(:success), shipped(:invalid), shipped(:rejected)], false, [
        crm(:matched)
      ])

      view = contact(conn)

      assert text(view, "#unit-tested-title") == "3 of 3 outcomes tested, 1 by this product"

      assert text(view, "#outcome-test-rejected") ==
               "Tested Passed on this commit, 7 of 9 queries"

      assert text(view, "#outcome-test-invalid") == "Tested by plugin"
      assert text(view, "#unit-queries") == "7 of 9"
    end

    test "a plugin outcome nobody tested is the plugin's gap, not the product's", %{
      conn: conn,
      dir: dir
    } do
      with_crm()
      results(dir, [shipped(:success), shipped(:invalid, :failed)], false, [crm(:matched)])
      view = contact(conn)

      assert text(view, "#unit-tested-title") == "1 of 3 outcomes failed"

      assert text(view, "#unit-tested") =~
               "Invalid failed in the plugin's tests. The plugin has no test of rejected, and neither does this product."

      assert text(view, "#outcome-test-invalid") ==
               "Failed The plugin's test failed against Goodbase 4d4d4d4"

      assert text(view, "#outcome-test-rejected") == "No results"
      refute has_element?(view, "#outcome-rejected .status-badge-error")

      results(dir, [shipped(:success), shipped(:invalid)], false, [crm(:matched)])
      view = contact(conn)
      assert text(view, "#unit-tested-title") == "2 of 3 outcomes tested by the plugin"

      {:ok, list, _} = live(conn, ~p"/admin/units")

      assert text(list, "#unit-tested-goodbase\\.crm\\.contacts\\.create") ==
               "Tested by plugin 2 of 3 outcomes passed"
    end

    test "out-of-date, missing and unreadable plugin results each say so and use none", %{
      conn: conn,
      dir: dir
    } do
      with_crm()

      for {state, title, heading, notice} <- [
            {:out_of_date, "No results for the installed code",
             "goodbase.crm's test results are out of date",
             "The plugin's code changed after its tests ran, so its results aren't used."},
            {:none, "The plugin ships no test results", "goodbase.crm ships no test results",
             "To prove an outcome here, tag one of this product's tests with goodbase.crm.contacts.create."},
            {:invalid, "The plugin's test results can't be read",
             "goodbase.crm's test results can't be read",
             "Its priv/goodbase/unit_results.json isn't a results file"},
            {nil, "No results from the plugin", "The test results don't mention goodbase.crm",
             "The plugin wasn't installed when this commit's tests ran"}
          ] do
        plugins = if state, do: [crm(state, nil)], else: []
        results(dir, [passed("shop.checkout", :success)], false, plugins)
        view = contact(conn)

        assert text(view, "#unit-plugin-results") =~ heading <> " " <> notice
        assert text(view, "#unit-tested-title") == title
        assert text(view, "#outcome-test-success") == "No results"
        refute has_element?(view, "#unit-outcomes .status-badge-error")

        {:ok, list, _} = live(conn, ~p"/admin/units")
        assert text(list, "#units-plugin-goodbase\\.crm") =~ heading

        assert text(list, "#unit-tested-goodbase\\.crm\\.contacts\\.create") ==
                 "No plugin results"
      end

      # The product's own test still counts while the plugin's results are out of date.
      own = passed("goodbase.crm.contacts.create", :success)
      results(dir, [own], false, [crm(:out_of_date, nil)])
      view = contact(conn)
      assert text(view, "#unit-tested-title") == "1 of 3 outcomes tested by this product"
      assert text(view, "#unit-tested") =~ "Invalid and rejected have no results."
      assert text(view, "#outcome-test-success") =~ "Tested Passed on this commit"
    end

    test "an operation past the limit reads not recorded: over the limit", %{conn: conn} do
      bulk = {"plugin acme.bulk feature_source bulk", Bulk, %{id: "acme.bulk", app: :bulk}}
      catalog = with_crm([bulk])
      assert {"acme.bulk.late", 1} in catalog.over_limit

      {:ok, list, _} = live(conn, ~p"/admin/units")
      render_async(list)
      assert text(list, "#unit-working-acme\\.bulk\\.late") == "Not recorded Over the limit"
      assert_received {:counts, keys, _}
      refute {"acme.bulk.late", 1} in keys

      {:ok, view, _} = live(conn, ~p"/admin/units/acme.bulk.late")
      _ = render_async(view)

      assert text(view, "#unit-working") ==
               "Is it working? Not recorded: over the limit This product already records 32 operations, the most it can. Turn one off with observe to record this one."

      assert text(view, "#unit-minutes") == "—"
    end

    test "an unknown unit goes back to the list", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/admin/units", flash: %{"error" => message}}}} =
               live(conn, ~p"/admin/units/shop.nothing")

      assert message =~ "No unit shop.nothing"
    end

    test "skipped catalog entries show on the list", %{conn: conn} do
      ExUnit.CaptureLog.capture_log(fn ->
        Features.publish!(
          sources: [{"test", Shop}, {"test", String}],
          strict: false,
          counts: Counts
        )
      end)

      {:ok, view, _} = live(conn, ~p"/admin/units")
      assert text(view, "#units-problems") =~ "is not a GoodBase.Features.Source"
    end
  end
end
