defmodule GoodBaseWeb.Admin.AccountsLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.{Accounts, Authorization, FeatureFlags}
  alias GoodBase.Authorization.Catalog
  alias GoodBase.FeatureFlags.Rollout

  test "non-superadmins get a 404 on index and show", %{conn: conn} do
    account = account_fixture()
    %{conn: conn} = register_and_log_in_user(%{conn: conn})

    assert_error_sent 404, fn -> get(conn, ~p"/admin/accounts") end
    assert_error_sent 404, fn -> get(conn, ~p"/admin/accounts/#{account.id}") end
  end

  describe "index" do
    setup :register_and_log_in_superadmin

    setup do
      tag = "acct#{System.unique_integer([:positive])}"
      alpha = account_fixture(%{name: "Alpha #{tag}", slug: "alpha-#{tag}"})

      beta =
        account_fixture(%{name: "Beta #{tag}", slug: "beta-#{tag}", status: :suspended})

      account_user_fixture(user_fixture(), alpha, :owner)
      {:ok, _} = Authorization.set_account_permissions(beta, :custom, ["members:view"])

      %{tag: tag, alpha: alpha, beta: beta}
    end

    test "filters by query, status, and permission mode and links to configure", c do
      {:ok, view, _html} = live(c.conn, ~p"/admin/accounts?query=ilike.#{c.tag}")

      assert has_element?(view, "#admin-account-#{c.alpha.id}", c.alpha.name)
      assert has_element?(view, "#admin-account-#{c.alpha.id} [data-role=members]", "1")
      assert has_element?(view, "#admin-account-#{c.alpha.id} [data-role=permissions]", "All")

      assert has_element?(view, "#admin-account-#{c.beta.id}", c.beta.name)
      assert has_element?(view, "#admin-account-#{c.beta.id} [data-role=permissions]", "Custom")
      assert has_element?(view, "#admin-account-#{c.beta.id} [data-role=permissions]", "1/")

      assert has_element?(
               view,
               ~s|#configure-account-#{c.alpha.id}[href="/admin/accounts/#{c.alpha.id}"]|
             )

      {:ok, view, _html} =
        live(c.conn, ~p"/admin/accounts?query=ilike.#{c.tag}&status=eq.suspended")

      refute has_element?(view, "#admin-account-#{c.alpha.id}")
      assert has_element?(view, "#admin-account-#{c.beta.id}")

      {:ok, view, _html} =
        live(c.conn, ~p"/admin/accounts?query=ilike.#{c.tag}&permission_mode=eq.custom")

      refute has_element?(view, "#admin-account-#{c.alpha.id}")
      assert has_element?(view, "#admin-account-#{c.beta.id}")

      {:ok, view, _html} = live(c.conn, ~p"/admin/accounts?query=ilike.nobody-#{c.tag}")
      assert has_element?(view, "#admin-accounts-empty")
    end
  end

  describe "show permissions configuration" do
    setup :register_and_log_in_superadmin

    test "returns 404 for unknown or malformed account id", %{conn: conn} do
      assert_error_sent 404, fn -> get(conn, ~p"/admin/accounts/not-a-uuid") end
      assert_error_sent 404, fn -> get(conn, ~p"/admin/accounts/#{Ecto.UUID.generate()}") end
    end

    test "switching to custom pre-checks the catalog, toggles groups, warns on empty, and saves",
         %{conn: conn} do
      account = account_fixture(%{name: "Acme Corp"})
      total = MapSet.size(Catalog.names())

      {:ok, view, _html} = live(conn, ~p"/admin/accounts/#{account.id}")

      assert has_element?(view, "#admin-account-slug", account.slug)
      assert has_element?(view, "#permissions-summary", "All #{total} permissions")
      refute has_element?(view, "#account-permissions-allowlist")

      view
      |> form("#account-permissions-form", %{"permissions" => %{"mode" => "custom"}})
      |> render_change()

      assert has_element?(view, "#account-permissions-allowlist")
      assert has_element?(view, "#permissions-summary", "#{total} of #{total} enabled")
      assert has_element?(view, "#permissions-dirty-indicator")

      view |> element("#toggle-feature-mcp") |> render_click()
      assert has_element?(view, "#permissions-summary", "#{total - 1} of #{total} enabled")
      assert has_element?(view, "#permissions-masked-notice")

      view |> element("#account-permissions-form") |> render_submit()

      assert {:ok, %{mode: :custom, permissions: allowed}} =
               Authorization.account_permission_config(account.id)

      refute MapSet.member?(allowed, "mcp:connect")
      assert MapSet.member?(allowed, "members:view")
      refute has_element?(view, "#permissions-dirty-indicator")

      view |> element("#permissions-clear-all") |> render_click()
      assert has_element?(view, "#permissions-empty-warning")
      assert has_element?(view, "#permissions-summary", "0 of #{total} enabled")

      view |> element("#discard-account-permissions") |> render_click()
      refute has_element?(view, "#permissions-empty-warning")
      assert has_element?(view, "#permissions-summary", "#{total - 1} of #{total} enabled")

      view
      |> form("#account-permissions-form", %{"permissions" => %{"mode" => "all"}})
      |> render_change()

      view |> element("#account-permissions-form") |> render_submit()
      assert {:ok, %{mode: :all}} = Authorization.account_permission_config(account.id)
    end

    test "restricting permissions immediately updates an open AccountRolesLive view", %{
      conn: super_conn
    } do
      account = account_fixture()
      owner = user_fixture()
      account_user_fixture(owner, account, :owner)

      owner_conn = log_in_user(build_conn(), owner)

      {:ok, roles_view, _html} =
        live(owner_conn, ~p"/dashboard/accounts/#{account.slug}/roles/new")

      assert has_element?(roles_view, "#permissions-mcp")
      assert has_element?(roles_view, "#permission-mcp-connect")

      {:ok, admin_view, _html} = live(super_conn, ~p"/admin/accounts/#{account.id}")

      admin_view
      |> form("#account-permissions-form", %{"permissions" => %{"mode" => "custom"}})
      |> render_change()

      admin_view |> element("#toggle-feature-mcp") |> render_click()
      admin_view |> element("#account-permissions-form") |> render_submit()

      _ = render(roles_view)
      refute has_element?(roles_view, "#permissions-mcp")
      refute has_element?(roles_view, "#permission-mcp-connect")
      assert has_element?(roles_view, "#permissions-members")
    end
  end

  describe "admin_account_sections extension hook" do
    setup :register_and_log_in_superadmin

    setup do
      previous = Application.fetch_env(:goodbase_web, :admin_account_sections)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:goodbase_web, :admin_account_sections, value)
          :error -> Application.delete_env(:goodbase_web, :admin_account_sections)
        end
      end)

      :ok
    end

    test "renders configured LiveComponent and function component sections and skips invalid ones",
         %{conn: conn, user: superadmin} do
      account = account_fixture(%{name: "Hooked Co", slug: "hooked-co"})

      Application.put_env(:goodbase_web, :admin_account_sections,
        permissions: [label: "Collision", component: UserAppWeb.AccountSectionComponent],
        feature_flags: [label: "Flag collision", component: UserAppWeb.AccountSectionComponent],
        status: [label: "Status collision", component: UserAppWeb.AccountSectionComponent],
        disabled: false,
        missing_mod: [label: "Missing", component: NonExistentSectionMod],
        missing_fun: [label: "Bad fun", component: {UserAppWeb.AccountSummarySection, :nope}],
        no_label: [component: UserAppWeb.AccountSectionComponent],
        billing: [label: "Billing", component: UserAppWeb.AccountSectionComponent],
        summary: [label: "Summary", component: {UserAppWeb.AccountSummarySection, :section}]
      )

      {:ok, view, _html} = live(conn, ~p"/admin/accounts/#{account.id}")

      assert has_element?(view, "#account-section-nav-permissions", "Permissions")
      assert has_element?(view, "#account-section-nav-feature_flags", "Feature flags")
      assert has_element?(view, "#account-section-nav-status", "Status")
      assert has_element?(view, "#account-section-nav-billing", "Billing")
      assert has_element?(view, "#account-section-nav-summary", "Summary")
      refute has_element?(view, "#account-section-nav-disabled")
      refute has_element?(view, "#account-section-nav-missing_mod")
      refute has_element?(view, "#account-section-nav-missing_fun")
      refute has_element?(view, "#account-section-nav-no_label")

      view |> element("#account-section-nav-billing") |> render_click()
      assert has_element?(view, "#user-app-billing-section")
      assert has_element?(view, "#user-app-billing-account", "hooked-co")
      assert has_element?(view, "#user-app-billing-plan", "starter")

      view |> element("#user-app-upgrade-btn") |> render_click()
      assert has_element?(view, "#user-app-billing-plan", "enterprise")
      assert render(view) =~ "Plan updated for Hooked Co."

      view |> element("#account-section-nav-summary") |> render_click()
      assert has_element?(view, "#user-app-summary-section")
      assert has_element?(view, "#user-app-summary-actor", superadmin.email)
      assert has_element?(view, "#user-app-summary-account", "Hooked Co")

      {:ok, view, _html} = live(conn, ~p"/admin/accounts/#{account.id}?section=unknown")
      assert has_element?(view, "#account-permissions-panel")
    end
  end

  describe "show feature flags section" do
    setup :register_and_log_in_superadmin

    test "renders empty state when no flags exist, and sets tri-state account overrides",
         %{conn: conn} do
      account = account_fixture(%{name: "Flagged Co"})
      other_account = account_fixture(%{name: "Other Co"})

      {:ok, view, _html} = live(conn, ~p"/admin/accounts/#{account.id}?section=feature_flags")
      assert has_element?(view, "#account-feature-flags-empty")
      assert has_element?(view, "#account-section-nav-feature_flags", "0")

      tag = System.unique_integer([:positive])

      {:ok, scoped_flag} =
        FeatureFlags.create_flag(%{
          name: "beta_export_#{tag}",
          description: "Allows CSV exports",
          enabled: false
        })

      {:ok, global_flag} =
        FeatureFlags.create_flag(%{
          name: "global_nav_#{tag}",
          enabled: true
        })

      {:ok, view, _html} = live(conn, ~p"/admin/accounts/#{account.id}?section=feature_flags")

      assert has_element?(view, "#account-flag-row-#{scoped_flag.id}", "beta_export_#{tag}")
      assert has_element?(view, "#account-flag-effective-#{scoped_flag.id}", "Off")
      assert has_element?(view, "#account-flag-reason-#{scoped_flag.id}", "Off globally")
      assert has_element?(view, "#account-flag-override-#{scoped_flag.id}")

      assert has_element?(
               view,
               ~s|#account-flag-inherit-#{scoped_flag.id}[aria-pressed="true"]|
             )

      assert has_element?(view, ~s|#account-flag-allow-#{scoped_flag.id}[aria-pressed="false"]|)
      assert has_element?(view, ~s|#account-flag-deny-#{scoped_flag.id}[aria-pressed="false"]|)

      assert has_element?(view, "#account-flag-effective-#{global_flag.id}", "On")
      assert has_element?(view, "#account-flag-reason-#{global_flag.id}", "On globally")

      assert has_element?(
               view,
               ~s|#account-flag-inherit-#{global_flag.id}[aria-pressed="true"]|
             )

      assert has_element?(view, "#account-section-nav-feature_flags", "1/2")

      view |> element("#account-flag-allow-#{scoped_flag.id}") |> render_click()

      assert %{enabled?: true, reason: {:account_override, true}} =
               FeatureFlags.evaluate(scoped_flag.name, account)

      assert has_element?(view, "#account-flag-effective-#{scoped_flag.id}", "On")
      assert has_element?(view, "#account-flag-reason-#{scoped_flag.id}", "Forced on")
      assert has_element?(view, ~s|#account-flag-allow-#{scoped_flag.id}[aria-pressed="true"]|)
      assert has_element?(view, ~s|#account-flag-inherit-#{scoped_flag.id}[aria-pressed="false"]|)
      assert has_element?(view, "#account-section-nav-feature_flags", "2/2")

      view |> element("#account-flag-deny-#{global_flag.id}") |> render_click()

      assert %{enabled?: false, reason: {:account_override, false}} =
               FeatureFlags.evaluate(global_flag.name, account)

      assert %{enabled?: true, reason: :global} = FeatureFlags.evaluate(global_flag.name)

      assert %{enabled?: true, reason: :global} =
               FeatureFlags.evaluate(global_flag.name, other_account)

      assert has_element?(view, "#account-flag-effective-#{global_flag.id}", "Off")
      assert has_element?(view, "#account-flag-reason-#{global_flag.id}", "Forced off")
      assert has_element?(view, ~s|#account-flag-deny-#{global_flag.id}[aria-pressed="true"]|)
      assert has_element?(view, "#account-section-nav-feature_flags", "1/2")

      view |> element("#account-flag-inherit-#{scoped_flag.id}") |> render_click()

      assert %{enabled?: false, reason: :default} =
               FeatureFlags.evaluate(scoped_flag.name, account)

      assert has_element?(view, "#account-flag-effective-#{scoped_flag.id}", "Off")
      assert has_element?(view, "#account-flag-reason-#{scoped_flag.id}", "Off globally")
      assert has_element?(view, ~s|#account-flag-inherit-#{scoped_flag.id}[aria-pressed="true"]|)
      assert has_element?(view, "#account-section-nav-feature_flags", "0/2")

      view |> element("#account-flag-inherit-#{global_flag.id}") |> render_click()

      assert %{enabled?: true, reason: :global} =
               FeatureFlags.evaluate(global_flag.name, account)

      assert has_element?(view, "#account-flag-effective-#{global_flag.id}", "On")
      assert has_element?(view, "#account-flag-reason-#{global_flag.id}", "On globally")
      assert has_element?(view, ~s|#account-flag-inherit-#{global_flag.id}[aria-pressed="true"]|)
      assert has_element?(view, "#account-section-nav-feature_flags", "1/2")
    end

    test "rejects changing a flag override after superadmin privilege is revoked on an open socket",
         %{
           conn: conn,
           user: superadmin
         } do
      account = account_fixture(%{name: "Revoked Co"})

      {:ok, flag} =
        FeatureFlags.create_flag(%{
          name: "revoked_test_#{System.unique_integer([:positive])}",
          enabled: false
        })

      {:ok, view, _html} = live(conn, ~p"/admin/accounts/#{account.id}?section=feature_flags")

      {:ok, _} = Accounts.set_superadmin(superadmin, false)

      view |> element("#account-flag-allow-#{flag.id}") |> render_click()

      refute FeatureFlags.enabled?(flag.name, account)
      assert render(view) =~ "not authorized"
    end

    test "surfaces not found flash when a flag is deleted before clicking an override", %{
      conn: conn
    } do
      account = account_fixture(%{name: "Deleted Flag Co"})

      {:ok, flag} =
        FeatureFlags.create_flag(%{
          name: "vanished_flag_#{System.unique_integer([:positive])}",
          enabled: false
        })

      {:ok, view, _html} = live(conn, ~p"/admin/accounts/#{account.id}?section=feature_flags")

      {:ok, _} = FeatureFlags.delete_flag(flag)

      view |> element("#account-flag-allow-#{flag.id}") |> render_click()

      assert render(view) =~ "Flag not found."
      refute has_element?(view, "#account-flag-row-#{flag.id}")
    end

    test "displays group rule effective status, reason label, and sidebar counter", %{conn: conn} do
      account = account_fixture(%{name: "Grouped Co"})
      tag = System.unique_integer([:positive])

      {:ok, allowed_flag} =
        FeatureFlags.create_flag(%{name: "group_allow_#{tag}", enabled: false})

      {:ok, denied_flag} =
        FeatureFlags.create_flag(%{name: "group_deny_#{tag}", enabled: true})

      {:ok, _} = FeatureFlags.set_group_override(allowed_flag, "active_accounts", true)
      {:ok, _} = FeatureFlags.set_group_override(denied_flag, "active_accounts", false)

      {:ok, view, _html} = live(conn, ~p"/admin/accounts/#{account.id}?section=feature_flags")

      assert has_element?(view, "#account-flag-effective-#{allowed_flag.id}", "On")

      assert has_element?(
               view,
               "#account-flag-reason-#{allowed_flag.id}",
               "Group: active_accounts"
             )

      assert has_element?(view, "#account-flag-effective-#{denied_flag.id}", "Off")

      assert has_element?(
               view,
               "#account-flag-reason-#{denied_flag.id}",
               "Denied by group: active_accounts"
             )

      assert has_element?(view, "#account-section-nav-feature_flags", "1/2")
    end

    test "displays accounts percentage rollout status and reason and supports tri-state overrides",
         %{conn: conn} do
      account = account_fixture(%{name: "Rollout Co"})
      tag = System.unique_integer([:positive])

      included_name =
        Enum.find_value(1..1000, fn i ->
          candidate = "rollout_in_#{tag}_#{i}"
          if Rollout.score(candidate, :account, account.id) < 2500, do: candidate
        end)

      excluded_name =
        Enum.find_value(1..1000, fn i ->
          candidate = "rollout_out_#{tag}_#{i}"
          if Rollout.score(candidate, :account, account.id) >= 2500, do: candidate
        end)

      assert is_binary(included_name)
      assert is_binary(excluded_name)

      {:ok, included_flag} = FeatureFlags.create_flag(%{name: included_name, enabled: false})
      {:ok, excluded_flag} = FeatureFlags.create_flag(%{name: excluded_name, enabled: false})
      {:ok, _} = FeatureFlags.set_rollout(included_flag, :accounts, 2500)
      {:ok, _} = FeatureFlags.set_rollout(excluded_flag, :accounts, 2500)

      assert %{enabled?: true, reason: {:rollout, :accounts, 2500, score: _in_score}} =
               FeatureFlags.evaluate(included_flag.name, account)

      assert %{enabled?: false, reason: {:rollout_excluded, :accounts, 2500, score: out_score}} =
               FeatureFlags.evaluate(excluded_flag.name, account)

      {:ok, view, _html} = live(conn, ~p"/admin/accounts/#{account.id}?section=feature_flags")

      assert has_element?(view, "#account-flag-effective-#{included_flag.id}", "On")
      assert has_element?(view, "#account-flag-reason-#{included_flag.id}", "25% rollout")

      assert has_element?(view, "#account-flag-effective-#{excluded_flag.id}", "Off")

      assert has_element?(
               view,
               "#account-flag-reason-#{excluded_flag.id}",
               "25% rollout (score #{Rollout.format_score(out_score)})"
             )

      assert has_element?(view, "#account-section-nav-feature_flags", "1/2")

      view |> element("#account-flag-allow-#{excluded_flag.id}") |> render_click()

      assert %{enabled?: true, reason: {:account_override, true}} =
               FeatureFlags.evaluate(excluded_flag.name, account)

      assert has_element?(view, "#account-flag-effective-#{excluded_flag.id}", "On")
      assert has_element?(view, "#account-flag-reason-#{excluded_flag.id}", "Forced on")
      assert has_element?(view, "#account-section-nav-feature_flags", "2/2")

      view |> element("#account-flag-deny-#{included_flag.id}") |> render_click()

      assert %{enabled?: false, reason: {:account_override, false}} =
               FeatureFlags.evaluate(included_flag.name, account)

      assert has_element?(view, "#account-flag-effective-#{included_flag.id}", "Off")
      assert has_element?(view, "#account-flag-reason-#{included_flag.id}", "Forced off")
      assert has_element?(view, "#account-section-nav-feature_flags", "1/2")

      view |> element("#account-flag-inherit-#{excluded_flag.id}") |> render_click()
      view |> element("#account-flag-inherit-#{included_flag.id}") |> render_click()

      assert %{enabled?: false, reason: {:rollout_excluded, :accounts, 2500, score: ^out_score}} =
               FeatureFlags.evaluate(excluded_flag.name, account)

      assert %{enabled?: true, reason: {:rollout, :accounts, 2500, score: _}} =
               FeatureFlags.evaluate(included_flag.name, account)

      assert has_element?(view, "#account-flag-effective-#{excluded_flag.id}", "Off")

      assert has_element?(
               view,
               "#account-flag-reason-#{excluded_flag.id}",
               "25% rollout (score #{Rollout.format_score(out_score)})"
             )

      assert has_element?(view, "#account-flag-effective-#{included_flag.id}", "On")
      assert has_element?(view, "#account-flag-reason-#{included_flag.id}", "25% rollout")
      assert has_element?(view, "#account-section-nav-feature_flags", "1/2")
    end
  end

  describe "show status section" do
    setup :register_and_log_in_superadmin

    test "suspends with confirmation, kicks open dashboard LiveViews, and reactivates", %{
      conn: super_conn
    } do
      account = account_fixture(%{name: "Suspend Co"})
      owner = user_fixture()
      account_user_fixture(owner, account, :owner)

      owner_conn = log_in_user(build_conn(), owner)

      {:ok, dashboard_view, _html} =
        live(owner_conn, ~p"/dashboard/accounts/#{account.slug}/roles")

      {:ok, admin_view, _html} =
        live(super_conn, ~p"/admin/accounts/#{account.id}?section=status")

      assert has_element?(admin_view, "#account-status-panel-badge", "Active")
      refute has_element?(admin_view, "#account-suspended-notice")

      admin_view |> element("#ask-suspend-account") |> render_click()
      assert has_element?(admin_view, "#confirm-suspend-account")

      admin_view |> element("#confirm-suspend-account button", "Cancel") |> render_click()
      refute has_element?(admin_view, "#confirm-suspend-account")

      admin_view |> element("#ask-suspend-account") |> render_click()
      admin_view |> element("#confirm-suspend-account-confirm") |> render_click()

      assert Accounts.get_account(account.id).status == :suspended
      assert has_element?(admin_view, "#account-status-panel-badge", "Suspended")
      assert has_element?(admin_view, "#account-suspended-notice")

      assert_redirect(dashboard_view, ~p"/dashboard")

      admin_view |> element("#reactivate-account") |> render_click()

      assert Accounts.get_account(account.id).status == :active
      assert has_element?(admin_view, "#account-status-panel-badge", "Active")
      refute has_element?(admin_view, "#account-suspended-notice")
    end
  end
end
