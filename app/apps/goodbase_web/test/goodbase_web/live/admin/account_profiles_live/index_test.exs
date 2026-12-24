defmodule GoodBaseWeb.Admin.AccountProfilesLive.IndexTest do
  use GoodBaseWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias GoodBase.{AccountProfiles, AccountProfilesFixtures, Repo, Spending, SpendingFixtures}
  alias GoodBase.Spending.{Call, Execution, Ledger, Report}

  test "the operator reviews an exact operation before changing it", %{conn: conn} do
    ctx = AccountProfilesFixtures.install!()
    conn = log_in_user(conn, ctx.operator.user)
    {:ok, view, _} = live(conn, "/admin/account-profiles")
    view |> form("#profile-search", filter: %{search: "pay_invoice"}) |> render_submit()
    assert has_element?(view, "#operations", "pay_invoice")
    assert has_element?(view, "#profile-submit[phx-disable-with]")

    view
    |> element("#profile-command")
    |> render_submit(%{
      "command" => %{
        "action" => "set_operation",
        "key" => "api.operation.pay_invoice",
        "value" => "deny"
      }
    })

    assert AccountProfiles.exposed?(ctx.member, :api, "pay_invoice")
    view |> element("#profile-apply") |> render_click()
    refute AccountProfiles.exposed?(ctx.member, :api, "pay_invoice")
    assert AccountProfiles.exposed?(ctx.member, :mcp, "pay_invoice")
  end

  test "operators only", %{conn: conn} do
    %{conn: conn} = register_and_log_in_user(%{conn: conn})
    assert_error_sent 404, fn -> get(conn, "/admin/account-profiles") end
  end

  test "account action has a keyboard label, stale review requires refresh", %{conn: conn} do
    ctx = AccountProfilesFixtures.install!()
    conn = log_in_user(conn, ctx.operator.user)
    {:ok, view, _} = live(conn, "/admin/account-profiles?account_id=#{ctx.account.id}")
    assert has_element?(view, ~s(button[aria-label="Deny api"]))
    view |> element(~s(button[aria-label="Deny api"])) |> render_click(%{"value" => ""})

    GoodBase.Repo.insert!(%GoodBase.AccountProfiles.Override{
      key: "mcp",
      value: %{"value" => "deny"}
    })

    view |> element("#profile-apply") |> render_click()
    assert has_element?(view, "#flash-error", "Preview again")
    refute has_element?(view, "#profile-apply")
    assert AccountProfiles.exposed?(ctx.member, :api, "pay_invoice")
  end

  test "review shows profile values and all bulk targets even without effective differences", %{
    conn: conn
  } do
    ctx = AccountProfilesFixtures.install!()
    {:ok, view, _} = live(log_in_user(conn, ctx.operator.user), "/admin/account-profiles")

    view
    |> element("#profile-command")
    |> render_submit(%{
      "command" => %{
        "action" => "edit",
        "profile_id" => ctx.custom.id,
        "values" => ~s({"exports":1234})
      }
    })

    assert has_element?(view, "#profile-preview[tabindex='-1']", "1234")
    view |> element("#profile-preview button", "Cancel") |> render_click()

    view
    |> element("#profile-command")
    |> render_submit(%{
      "command" => %{
        "action" => "bulk_assign",
        "profile_id" => ctx.custom.id,
        "account_ids" => ctx.other.id
      }
    })

    assert has_element?(view, "#profile-preview", ctx.other.id)
  end

  test "paging cannot renew the confirmation token after a policy change", %{conn: conn} do
    ctx = AccountProfilesFixtures.install!()
    {:ok, view, _} = live(log_in_user(conn, ctx.operator.user), "/admin/account-profiles")
    view |> element(~s(button[aria-label="Deny api"])) |> render_click()

    GoodBase.Repo.insert!(%GoodBase.AccountProfiles.Override{
      key: "mcp",
      value: %{"value" => "deny"}
    })

    render_click(view, "diff", %{"step" => "1"})
    assert has_element?(view, "#flash-error", "Preview again")
    refute has_element?(view, "#profile-apply")
  end

  test "a reset discards any remaining amount from the command form", %{conn: conn} do
    ctx = AccountProfilesFixtures.install!()
    {:ok, view, _} = live(log_in_user(conn, ctx.operator.user), "/admin/account-profiles")

    view
    |> element("#profile-command")
    |> render_submit(%{
      "command" => %{
        "key" => "spending.monthly.total",
        "action" => "reset_global",
        "value" => "$10.00"
      }
    })

    assert has_element?(view, "#profile-preview", "spending.monthly.total")
    refute has_element?(view, "#profile-preview", "$10.00")
  end

  test "independent control validates USD and call counts and rejects a stale edit", %{conn: conn} do
    ctx = AccountProfilesFixtures.install!()
    view = open_spending(conn, ctx)
    target = "account/" <> ctx.account.id
    params = %{amount: "0.123456789", calls: "8", window: "weekly", reason: "review"}

    for invalid <- [%{params | amount: "1e4"}, %{params | calls: "8.5"}] do
      submit_control(view, "#spending-edit-policy", invalid)
      assert has_element?(view, "#flash-error", "Check the limits")
    end

    submit_control(view, "#spending-edit-policy", params)

    assert {:ok,
            %{revision: 1, limits: %{"money" => 123_456_789, "calls" => 8}, window: "weekly"}} =
             Spending.policy(ctx.operator, target)

    view |> element("#spending-edit-policy") |> render_click()
    assert {:ok, 2} = Spending.pause(ctx.operator, target, 1, true, "maintenance")
    view |> form("#control-change", control: %{params | amount: "3"}) |> render_submit()
    assert has_element?(view, "#flash-error", "Revision changed")

    assert {:ok, %{paused: true, limits: %{"money" => 123_456_789}}} =
             Spending.policy(ctx.operator, target)
  end

  test "operators can estimate, confirm and dismiss receipts without offering legacy ceilings", %{
    conn: conn
  } do
    ctx = AccountProfilesFixtures.install!()
    call = uncertain_call(ctx)
    free = uncertain_call(ctx)
    view = open_spending(conn, ctx)
    assert has_element?(view, "#spending-categories", "Unclassified")
    refute has_element?(view, "#monthly-policy option", "Unclassified")
    button = "#spending-resolve-#{call.id}"
    params = %{decision: "confirmed", reason: "review", evidence: "bill", units: "{"}
    submit_control(view, button, params)
    assert has_element?(view, "#flash-error", "Check the limits")
    assert receipt(ctx, call.id).revision == 1

    stale = open_spending(conn, ctx)
    stale |> element(button) |> render_click()
    submit_control(view, button, %{params | decision: "estimate", evidence: "missing"})
    stale |> form("#control-change", control: %{params | decision: "unbilled"}) |> render_submit()
    assert has_element?(stale, "#flash-error", "Revision changed")
    assert receipt(ctx, call.id).state == "estimated"
    submit_control(view, button, %{params | units: ~s({"tokens":3})})
    assert %{state: "confirmed", units: %{"money" => 3}} = receipt(ctx, call.id)
    refute has_element?(view, button)

    submit_control(view, "#spending-resolve-#{free.id}", %{
      params
      | decision: "unbilled",
        evidence: "free"
    })

    assert receipt(ctx, free.id).state == "unbilled"
  end

  defp receipt(ctx, id) do
    today = DateTime.to_date(Ledger.now())

    {:ok, %{items: items}} =
      Report.calls(ctx.operator, {:account, ctx.account.id}, %{
        from: Date.beginning_of_month(today),
        to: Date.end_of_month(today),
        page: 1,
        page_size: 25
      })

    Enum.find(items, &(&1.id == id))
  end

  defp open_spending(conn, ctx) do
    {:ok, view, _} =
      live(
        log_in_user(conn, ctx.operator.user),
        "/admin/account-profiles?account_id=#{ctx.account.id}"
      )

    view |> element("button[phx-value-name=spending]") |> render_click()

    assert has_element?(
             view,
             ~s([role=group][aria-label="Profile sections"] button[phx-value-name=spending][aria-pressed=true])
           )

    view
  end

  defp submit_control(view, button, params) do
    view |> element(button) |> render_click()
    view |> form("#control-change", control: params) |> render_submit()
  end

  defp uncertain_call(ctx) do
    execution =
      Repo.insert!(%Execution{
        account_id: ctx.account.id,
        user_id: ctx.member.user.id,
        membership_id: ctx.member.account_user.id,
        operation: "demo",
        origin: Ecto.UUID.generate(),
        binding: "binding",
        ceilings: %{}
      })

    op = SpendingFixtures.operation("agent")
    now = Ledger.now()

    Repo.insert!(%Call{
      execution_id: execution.id,
      effect: Ecto.UUID.generate(),
      digest: "digest",
      period: DateTime.to_date(now),
      state: "uncertain",
      quote: Map.put(SpendingFixtures.quote(op), "sku", op.sku),
      allocations: [],
      units: SpendingFixtures.receipt("uncertain").units,
      inserted_at: now
    })
  end

  test "spending summary, exact USD preview and independent pause", %{conn: conn} do
    ctx = AccountProfilesFixtures.install!()

    {:ok, view, _} =
      live(
        log_in_user(conn, ctx.operator.user),
        "/admin/account-profiles?account_id=#{ctx.account.id}"
      )

    view |> element("button[phx-value-name=spending]") |> render_click()
    assert has_element?(view, "#spending-categories", "Unlimited")

    assert has_element?(
             view,
             "#monthly-policy .ui-form-actions #monthly-submit[phx-disable-with]"
           )

    assert has_element?(view, "#provider-calls", "No provider calls")

    view
    |> form("#monthly-policy",
      monthly: %{
        key: "spending.monthly.total",
        mode: "amount",
        amount: "30.000000001",
        reason: "budget"
      }
    )
    |> render_submit()

    assert has_element?(view, "#profile-preview[tabindex='-1']", "$30.000000001")
    view |> element("#profile-apply") |> render_click()
    assert has_element?(view, "#spending-categories", "$30.000000001")
    view |> element("#spending-pause") |> render_click()
    assert has_element?(view, "#spending-dialog[role=dialog][phx-key=Escape]")
    assert has_element?(view, "#spending-cancel[phx-click=spending-close]")
    assert has_element?(view, "#spending-submit[phx-disable-with]")
    view |> form("#control-change", control: %{reason: "maintenance"}) |> render_submit()
    assert has_element?(view, "#spending-pause", "Resume")
  end

  test "installation and profile views separate financial attribution from current usage", %{
    conn: conn
  } do
    ctx = AccountProfilesFixtures.install!()
    conn = log_in_user(conn, ctx.operator.user)

    for suffix <- ["", "?profile_id=#{ctx.custom.id}"] do
      {:ok, view, _} = live(conn, "/admin/account-profiles" <> suffix)
      view |> element("button[phx-value-name=spending]") |> render_click()
      assert has_element?(view, "#spending-summary", "reservation")
      assert has_element?(view, "#spending-categories", "Unlimited")
      assert has_element?(view, "#spending-earlier")
      assert has_element?(view, "#spending-coverage", "Coverage dates unknown")
      assert has_element?(view, "#current-usage", "No current usage")
      assert has_element?(view, "#monthly-policy")
      refute has_element?(view, "#spending-categories td[data-label=Remaining]")
    end
  end

  test "stale control revision and revoked operator both prevent changes", %{conn: conn} do
    ctx = AccountProfilesFixtures.install!()

    {:ok, view, _} =
      live(
        log_in_user(conn, ctx.operator.user),
        "/admin/account-profiles?account_id=#{ctx.account.id}"
      )

    view |> element("button[phx-value-name=spending]") |> render_click()
    view |> element("#spending-pause") |> render_click()
    key = "account/" <> ctx.account.id

    assert {:ok, 1} =
             GoodBase.Spending.set_policy(
               ctx.operator,
               key,
               0,
               %{"money" => 10, "calls" => 2},
               "test"
             )

    view |> form("#control-change", control: %{reason: "maintenance"}) |> render_submit()
    assert has_element?(view, "#flash-error", "Revision changed")

    assert {:ok, %{paused: false}} = GoodBase.Spending.policy(ctx.operator, key)
    view |> element("#spending-pause") |> render_click()
    GoodBase.Repo.update!(Ecto.Changeset.change(ctx.operator.user, superadmin: false))

    assert {:error, {:redirect, %{to: "/"}}} =
             view |> form("#control-change", control: %{reason: "maintenance"}) |> render_submit()
  end

  test "malformed amounts are rejected and submitted account IDs cannot switch targets", %{
    conn: conn
  } do
    ctx = AccountProfilesFixtures.install!()

    {:ok, view, _} =
      live(
        log_in_user(conn, ctx.operator.user),
        "/admin/account-profiles?account_id=#{ctx.account.id}"
      )

    view |> element("button[phx-value-name=spending]") |> render_click()

    params = %{
      "account_id" => ctx.other.id,
      "key" => "spending.monthly.total",
      "mode" => "amount",
      "amount" => "1e4",
      "reason" => "budget"
    }

    render_submit(view, "monthly-preview", %{"monthly" => params})
    assert has_element?(view, "#flash-error", "Enter a USD amount")
    refute has_element?(view, "#profile-preview")

    invalid_expiry =
      Map.merge(params, %{
        "amount" => "1",
        "temporary" => "temporary",
        "expiry" => "2030-01-01T00:00:00"
      })

    render_submit(view, "monthly-preview", %{"monthly" => invalid_expiry})
    assert has_element?(view, "#flash-error", "time zone offset")

    render_submit(view, "monthly-preview", %{
      "monthly" => %{params | "amount" => "9007199.254740991"}
    })

    assert has_element?(view, "#profile-preview", "$9,007,199.254740991")
    assert has_element?(view, "#profile-preview", ctx.account.id)
    refute has_element?(view, "#profile-preview", ctx.other.id)
  end
end
