defmodule GoodBaseWeb.Admin.FeatureFlagsLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.{Accounts, FeatureFlags, Repo}
  alias GoodBase.FeatureFlags.{Definition, FlagGroup, Rollout}

  defmodule TestCatalogSource do
    @moduledoc false
    @behaviour GoodBase.FeatureFlags.Source

    @impl true
    def key, do: "ui_test_catalog"

    @impl true
    def name, do: "Checkout"

    @impl true
    def flags do
      [
        Definition.new(
          name: :ui_declared_unconfigured,
          description: "Declared in code only.",
          owner: "growth",
          sunset_on: ~D[2099-06-30]
        ),
        Definition.new(
          name: :ui_declared_configured,
          description: "Configured from catalog.",
          owner: "checkout",
          sunset_on: ~D[2099-12-31]
        ),
        Definition.new(
          name: :ui_past_sunset,
          description: "Legacy rollout due for removal.",
          owner: "platform",
          sunset_on: ~D[2020-01-01]
        )
      ]
    end
  end

  defp with_catalog_sources(sources) do
    prev_extra = Application.get_env(:goodbase, :extra_feature_flag_sources)
    prev_ff = Application.get_env(:goodbase, GoodBase.FeatureFlags)

    on_exit(fn ->
      restore_env(:extra_feature_flag_sources, prev_extra)
      restore_env(GoodBase.FeatureFlags, prev_ff)
    end)

    Application.delete_env(:goodbase, :extra_feature_flag_sources)
    Application.put_env(:goodbase, GoodBase.FeatureFlags, sources: sources)
  end

  defp restore_env(key, nil), do: Application.delete_env(:goodbase, key)
  defp restore_env(key, value), do: Application.put_env(:goodbase, key, value)

  describe "access" do
    test "signed-out users go to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/feature-flags")
    end

    test "non-superadmins get a 404", %{conn: conn} do
      %{conn: conn} = register_and_log_in_user(%{conn: conn})
      assert_error_sent 404, fn -> get(conn, ~p"/admin/feature-flags") end
    end
  end

  describe "index" do
    setup :register_and_log_in_superadmin

    test "creates, switches and deletes a flag", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")
      assert has_element?(view, "#feature-flags-empty")

      view
      |> form("#feature-flag-form", flag: %{name: "new_checkout", description: "Checkout v2"})
      |> render_submit()

      [flag] = FeatureFlags.list_flags()
      assert flag.name == "new_checkout"
      refute FeatureFlags.enabled?(:new_checkout)
      assert has_element?(view, "#feature-flag-#{flag.id}", "Checkout v2")
      assert has_element?(view, "#feature-flag-accounts-#{flag.id}", "None")

      view |> element("#feature-flag-switch-#{flag.id}") |> render_click()
      assert FeatureFlags.enabled?(:new_checkout)
      assert has_element?(view, "#feature-flag-accounts-#{flag.id}", "All")

      view |> element("#feature-flag-switch-#{flag.id}") |> render_click()
      refute FeatureFlags.enabled?(:new_checkout)

      view |> element("#delete-feature-flag-#{flag.id}") |> render_click()
      view |> element("#delete-feature-flag-confirm") |> render_click()
      assert FeatureFlags.list_flags() == []
      assert has_element?(view, "#feature-flags-empty")
    end

    test "shows the error for an invalid name and keeps nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")

      view |> form("#feature-flag-form", flag: %{name: "Bad Name"}) |> render_submit()

      assert has_element?(view, "#feature-flag-form", "starting with a letter")
      assert FeatureFlags.list_flags() == []
    end

    test "a switch event naming the state it wants is idempotent", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")

      render_click(view, "set_enabled", %{"id" => flag.id, "enabled" => "true"})
      render_click(view, "set_enabled", %{"id" => flag.id, "enabled" => "true"})
      assert FeatureFlags.enabled?(:beta)
    end

    test "shows allow and deny override summaries for globally off and on flags", %{conn: conn} do
      {:ok, allow_only} = FeatureFlags.create_flag(%{name: "beta_allow"})
      {:ok, _} = FeatureFlags.set_account_override(allow_only, account_fixture(), true)
      {:ok, _} = FeatureFlags.set_account_override(allow_only, account_fixture(), true)

      {:ok, deny_only} = FeatureFlags.create_flag(%{name: "beta_deny"})
      {:ok, _} = FeatureFlags.set_account_override(deny_only, account_fixture(), false)

      {:ok, mixed} = FeatureFlags.create_flag(%{name: "beta_mixed"})
      {:ok, _} = FeatureFlags.set_account_override(mixed, account_fixture(), true)
      {:ok, _} = FeatureFlags.set_account_override(mixed, account_fixture(), true)
      {:ok, _} = FeatureFlags.set_account_override(mixed, account_fixture(), false)

      {:ok, global_all} = FeatureFlags.create_flag(%{name: "global_all", enabled: true})

      {:ok, global_except} = FeatureFlags.create_flag(%{name: "global_except", enabled: true})
      {:ok, _} = FeatureFlags.set_account_override(global_except, account_fixture(), false)

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")

      assert has_element?(view, "#feature-flag-accounts-#{allow_only.id}", "2 allowed")
      assert has_element?(view, "#feature-flag-accounts-#{deny_only.id}", "1 denied")
      assert has_element?(view, "#feature-flag-accounts-#{mixed.id}", "2 allowed, 1 denied")
      assert has_element?(view, "#feature-flag-accounts-#{global_all.id}", "All")
      assert has_element?(view, "#feature-flag-accounts-#{global_except.id}", "All except 1")
    end

    test "shows Targeting column summaries for rollouts, groups, accounts, and users", %{
      conn: conn
    } do
      {:ok, accounts_rollout} = FeatureFlags.create_flag(%{name: "rollout_accounts"})
      {:ok, _} = FeatureFlags.set_rollout(accounts_rollout, :accounts, 2500)

      {:ok, combined} = FeatureFlags.create_flag(%{name: "combined_rules"})
      {:ok, _} = FeatureFlags.set_rollout(combined, :users, 50)
      {:ok, _} = FeatureFlags.set_group_override(combined, "superadmins", true)
      {:ok, _} = FeatureFlags.set_group_override(combined, "account_owners", false)
      {:ok, _} = FeatureFlags.set_account_override(combined, account_fixture(), true)
      {:ok, _} = FeatureFlags.set_account_override(combined, account_fixture(), true)
      {:ok, _} = FeatureFlags.set_user_override(combined, user_fixture(), true)

      {:ok, time_rollout} = FeatureFlags.create_flag(%{name: "rollout_time"})
      {:ok, _} = FeatureFlags.set_rollout(time_rollout, :time, 1000)

      {:ok, global_with_rules} =
        FeatureFlags.create_flag(%{name: "global_with_rules", enabled: true})

      {:ok, _} = FeatureFlags.set_account_override(global_with_rules, account_fixture(), false)
      {:ok, _} = FeatureFlags.set_group_override(global_with_rules, "suspended_accounts", false)
      {:ok, _} = FeatureFlags.set_user_override(global_with_rules, user_fixture(), false)
      {:ok, _} = FeatureFlags.set_user_override(global_with_rules, user_fixture(), true)

      {:ok, view, html} = live(conn, ~p"/admin/feature-flags")

      assert html =~ "Targeting"

      assert has_element?(
               view,
               "#feature-flag-accounts-#{accounts_rollout.id}",
               "25% of accounts"
             )

      assert has_element?(
               view,
               "#feature-flag-accounts-#{combined.id}",
               "0.5% of users · 2 groups · 2 allowed · 1 user"
             )

      assert has_element?(view, "#feature-flag-accounts-#{time_rollout.id}", "10% of time")

      assert has_element?(
               view,
               "#feature-flag-accounts-#{global_with_rules.id}",
               "All except 1 account · 1 group · 2 users"
             )
    end

    test "an event for a flag deleted meanwhile shows an error", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")
      {:ok, _flag} = FeatureFlags.delete_flag(flag)

      assert render_click(view, "set_enabled", %{"id" => flag.id, "enabled" => "true"}) =~
               "Flag not found."

      assert has_element?(view, "#feature-flags-empty")
    end

    test "refuses mutations with flash error if superadmin is revoked mid-session", %{
      conn: conn,
      user: user
    } do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "guarded"})
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")

      {:ok, _} = Accounts.set_superadmin(user, false)

      html =
        view
        |> form("#feature-flag-form", flag: %{name: "blocked_flag"})
        |> render_submit()

      assert html =~ "not authorized"
      assert {:error, :not_found} = FeatureFlags.get_flag_by_name("blocked_flag")

      html = view |> element("#feature-flag-switch-#{flag.id}") |> render_click()
      assert html =~ "not authorized"
      refute FeatureFlags.enabled?(:guarded)

      view |> element("#delete-feature-flag-#{flag.id}") |> render_click()
      html = view |> element("#delete-feature-flag-confirm") |> render_click()
      assert html =~ "not authorized"
      assert {:ok, _} = FeatureFlags.get_flag(flag.id)
    end
  end

  describe "show" do
    setup :register_and_log_in_superadmin

    test "an unknown flag id is a 404", %{conn: conn} do
      assert_error_sent 404, fn -> get(conn, ~p"/admin/feature-flags/#{Ecto.UUID.generate()}") end
      assert_error_sent 404, fn -> get(conn, ~p"/admin/feature-flags/not-an-id") end
    end

    test "toggles global state", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")

      assert has_element?(view, "#feature-flag-global-state", "Off globally")

      view |> element("#feature-flag-global-switch") |> render_click()

      assert FeatureFlags.enabled?(:beta)
      assert has_element?(view, "#feature-flag-global-state", "On globally")

      view |> element("#feature-flag-global-switch") |> render_click()

      refute FeatureFlags.enabled?(:beta)
      assert has_element?(view, "#feature-flag-global-state", "Off globally")
    end

    test "edits description via dialog and validates length", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta", description: "Initial"})
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")

      assert has_element?(view, "#feature-flag-description", "Initial")

      view |> element("#edit-feature-flag-description-button") |> render_click()
      assert has_element?(view, "#edit-feature-flag-description")

      view
      |> form("#edit-feature-flag-description-form",
        flag: %{description: String.duplicate("x", 501)}
      )
      |> render_submit()

      assert has_element?(view, "#edit-feature-flag-description-form", "at most 500")
      assert {:ok, %{description: "Initial"}} = FeatureFlags.get_flag(flag.id)

      view
      |> form("#edit-feature-flag-description-form", flag: %{description: "Updated rollout"})
      |> render_submit()

      refute has_element?(view, "#edit-feature-flag-description")
      assert has_element?(view, "#feature-flag-description", "Updated rollout")
      assert {:ok, %{description: "Updated rollout"}} = FeatureFlags.get_flag(flag.id)
    end

    test "adds Force on and Force off overrides, flips, clears one, and clears all", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      first = account_fixture()
      second = account_fixture()
      other = account_fixture()

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")
      assert has_element?(view, "#feature-flag-accounts-empty")
      refute has_element?(view, "#ask-clear-feature-flag-accounts")

      view
      |> form("#feature-flag-account-form", account: %{slug: "no-such-account"})
      |> render_submit()

      assert has_element?(view, "#feature-flag-account-form", "no account has this slug")

      view
      |> form("#feature-flag-account-form", account: %{slug: " #{first.slug} "})
      |> render_submit()

      assert has_element?(view, "#feature-flag-account-#{first.id}", first.name)
      assert has_element?(view, "#feature-flag-account-override-#{first.id}", "Force on")

      assert FeatureFlags.evaluate(:beta, first) == %{
               enabled?: true,
               reason: {:account_override, true}
             }

      refute FeatureFlags.enabled?(:beta, other)

      view
      |> form("#feature-flag-account-form", account: %{slug: second.slug, enabled: "false"})
      |> render_submit()

      assert has_element?(view, "#feature-flag-account-override-#{second.id}", "Force off")

      assert FeatureFlags.evaluate(:beta, second) == %{
               enabled?: false,
               reason: {:account_override, false}
             }

      view |> element("#flip-feature-flag-account-#{first.id}") |> render_click()
      assert has_element?(view, "#feature-flag-account-override-#{first.id}", "Force off")

      assert FeatureFlags.evaluate(:beta, first) == %{
               enabled?: false,
               reason: {:account_override, false}
             }

      view |> element("#remove-feature-flag-account-#{first.id}") |> render_click()
      refute has_element?(view, "#feature-flag-account-#{first.id}")
      assert has_element?(view, "#feature-flag-account-#{second.id}")

      view |> element("#ask-clear-feature-flag-accounts") |> render_click()
      assert has_element?(view, "#clear-feature-flag-accounts")
      view |> element("#clear-feature-flag-accounts-confirm") |> render_click()

      refute has_element?(view, "#clear-feature-flag-accounts")
      assert has_element?(view, "#feature-flag-accounts-empty")
      assert FeatureFlags.list_flag_account_overrides(flag) == []
    end

    test "defaults add-account override selector to Force off when globally on", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "global_rollout", enabled: true})
      account = account_fixture()

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")

      view
      |> form("#feature-flag-account-form", account: %{slug: account.slug})
      |> render_submit()

      assert has_element?(view, "#feature-flag-account-override-#{account.id}", "Force off")

      assert FeatureFlags.evaluate(:global_rollout, account) == %{
               enabled?: false,
               reason: {:account_override, false}
             }
    end

    test "evaluates an account and shows inline error for unknown slug", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "global_check", enabled: true})
      denied = account_fixture()
      inherited = account_fixture()
      {:ok, _} = FeatureFlags.set_account_override(flag, denied, false)

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")

      view
      |> form("#feature-flag-evaluate-form", evaluate: %{slug: denied.slug})
      |> render_submit()

      assert has_element?(view, "#feature-flag-evaluation-state", "Off")

      assert has_element?(
               view,
               "#feature-flag-evaluation-result",
               "Forced off by account override"
             )

      view
      |> form("#feature-flag-evaluate-form", evaluate: %{slug: inherited.slug})
      |> render_submit()

      assert has_element?(view, "#feature-flag-evaluation-state", "On")
      assert has_element?(view, "#feature-flag-evaluation-result", "Enabled globally")

      view
      |> form("#feature-flag-evaluate-form", evaluate: %{slug: "unknown-slug"})
      |> render_submit()

      assert has_element?(view, "#feature-flag-evaluate-form", "no account has this slug")
      refute has_element?(view, "#feature-flag-evaluation-result")
    end

    test "adding an account to a flag deleted meanwhile goes back to the list", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      account = account_fixture()
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")
      {:ok, _flag} = FeatureFlags.delete_flag(flag)

      view
      |> form("#feature-flag-account-form", account: %{slug: account.slug})
      |> render_submit()

      assert_redirect(view, ~p"/admin/feature-flags")
    end

    test "setting a group rule on a flag deleted meanwhile redirects to index with Flag not found flash",
         %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "vanished_group_flag"})
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")
      {:ok, _flag} = FeatureFlags.delete_flag(flag)

      {:ok, _index_view, html} =
        view
        |> element("#feature-flag-group-allow-account_owners")
        |> render_click()
        |> follow_redirect(conn, ~p"/admin/feature-flags")

      assert html =~ "Flag not found."
    end

    test "refuses Show mutations with flash error if superadmin is revoked mid-session", %{
      conn: conn,
      user: user
    } do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "guarded_show", description: "Original"})
      existing = account_fixture()
      other = account_fixture()
      {:ok, _} = FeatureFlags.set_account_override(flag, existing, true)

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")
      {:ok, _} = Accounts.set_superadmin(user, false)

      assert view |> element("#feature-flag-global-switch") |> render_click() =~ "not authorized"
      refute FeatureFlags.enabled?(:guarded_show)

      view |> element("#edit-feature-flag-description-button") |> render_click()

      html =
        view
        |> form("#edit-feature-flag-description-form", flag: %{description: "Hacked"})
        |> render_submit()

      assert html =~ "not authorized"
      assert {:ok, %{description: "Original"}} = FeatureFlags.get_flag(flag.id)

      html =
        view
        |> form("#feature-flag-account-form", account: %{slug: other.slug, enabled: "true"})
        |> render_submit()

      assert html =~ "not authorized"
      refute FeatureFlags.enabled?(:guarded_show, other)

      nonexistent_slug_html =
        view
        |> form("#feature-flag-account-form",
          account: %{slug: "nonexistent-slug", enabled: "true"}
        )
        |> render_submit()

      assert nonexistent_slug_html =~ "not authorized"
      refute nonexistent_slug_html =~ "no account has this slug"

      assert view |> element("#flip-feature-flag-account-#{existing.id}") |> render_click() =~
               "not authorized"

      assert FeatureFlags.enabled?(:guarded_show, existing)

      assert view |> element("#remove-feature-flag-account-#{existing.id}") |> render_click() =~
               "not authorized"

      assert FeatureFlags.enabled?(:guarded_show, existing)

      view |> element("#ask-clear-feature-flag-accounts") |> render_click()

      assert view |> element("#clear-feature-flag-accounts-confirm") |> render_click() =~
               "not authorized"

      assert length(FeatureFlags.list_flag_account_overrides(flag)) == 1
    end

    test "configures rollout via preset and custom decimal, validates range, shows paused notice, and clears",
         %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "gradual_rollout"})
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")

      assert has_element?(view, "#feature-flag-rollout-badge", "None")
      refute has_element?(view, "#feature-flag-rollout-paused-notice")

      view
      |> form("#feature-flag-rollout-form", rollout: %{rollout_type: "accounts"})
      |> render_change()

      view |> element("#rollout-preset-25") |> render_click()
      view |> form("#feature-flag-rollout-form") |> render_submit()

      assert {:ok, %{rollout_type: :accounts, rollout_basis_points: 2500}} =
               FeatureFlags.get_flag(flag.id)

      assert has_element?(view, "#feature-flag-rollout-badge", "25% of accounts")
      refute has_element?(view, "#feature-flag-rollout-paused-notice")

      view
      |> form("#feature-flag-rollout-form",
        rollout: %{rollout_type: "accounts", percentage: "0.5"}
      )
      |> render_submit()

      assert {:ok, %{rollout_type: :accounts, rollout_basis_points: 50}} =
               FeatureFlags.get_flag(flag.id)

      assert has_element?(view, "#feature-flag-rollout-badge", "0.5% of accounts")

      for invalid <- ["0", "100", "abc"] do
        view
        |> form("#feature-flag-rollout-form",
          rollout: %{rollout_type: "accounts", percentage: invalid}
        )
        |> render_submit()

        assert has_element?(view, "#feature-flag-rollout-form", "0.01 and 99.99")

        assert {:ok, %{rollout_type: :accounts, rollout_basis_points: 50}} =
                 FeatureFlags.get_flag(flag.id)
      end

      view |> element("#feature-flag-global-switch") |> render_click()
      assert has_element?(view, "#feature-flag-rollout-paused-notice", "paused")

      view
      |> form("#feature-flag-rollout-form", rollout: %{rollout_type: "none"})
      |> render_submit()

      assert {:ok, %{rollout_type: :none, rollout_basis_points: nil}} =
               FeatureFlags.get_flag(flag.id)

      assert has_element?(view, "#feature-flag-rollout-badge", "None")
      refute has_element?(view, "#feature-flag-rollout-paused-notice")
    end

    test "adds, flips, and clears user overrides by email and rejects unknown email", %{
      conn: conn
    } do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "user_beta"})
      alice = user_fixture()
      bob = user_fixture()

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")
      assert has_element?(view, "#feature-flag-users-empty")

      view
      |> form("#feature-flag-user-form", user: %{email: "nobody@example.com"})
      |> render_submit()

      assert has_element?(view, "#feature-flag-user-form", "no user has this email")

      view
      |> form("#feature-flag-user-form", user: %{email: " #{alice.email} "})
      |> render_submit()

      assert has_element?(view, "#feature-flag-user-#{alice.id}", alice.email)
      assert has_element?(view, "#feature-flag-user-override-#{alice.id}", "Force on")

      assert FeatureFlags.evaluate(:user_beta, alice) == %{
               enabled?: true,
               reason: {:user_override, true}
             }

      view
      |> form("#feature-flag-user-form", user: %{email: bob.email, enabled: "false"})
      |> render_submit()

      assert has_element?(view, "#feature-flag-user-override-#{bob.id}", "Force off")

      assert FeatureFlags.evaluate(:user_beta, bob) == %{
               enabled?: false,
               reason: {:user_override, false}
             }

      view |> element("#flip-feature-flag-user-#{alice.id}") |> render_click()
      assert has_element?(view, "#feature-flag-user-override-#{alice.id}", "Force off")

      assert FeatureFlags.evaluate(:user_beta, alice) == %{
               enabled?: false,
               reason: {:user_override, false}
             }

      view |> element("#remove-feature-flag-user-#{alice.id}") |> render_click()
      refute has_element?(view, "#feature-flag-user-#{alice.id}")
      assert has_element?(view, "#feature-flag-user-#{bob.id}")
      assert [%{user: %{id: bob_id}}] = FeatureFlags.list_flag_user_overrides(flag)
      assert bob_id == bob.id
    end

    test "toggles built-in group rules and clears orphaned DB group keys", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "group_beta"})

      Repo.insert!(%FlagGroup{
        feature_flag_id: flag.id,
        group_key: "legacy_beta",
        enabled: true
      })

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")

      assert has_element?(view, "#feature-flag-group-account_owners", "Account owners")
      assert has_element?(view, "#feature-flag-group-inherit-account_owners[aria-pressed='true']")
      assert has_element?(view, "#feature-flag-group-orphan-legacy_beta", "Unknown group")

      view |> element("#feature-flag-group-allow-account_owners") |> render_click()
      assert has_element?(view, "#feature-flag-group-allow-account_owners[aria-pressed='true']")

      assert Enum.any?(
               FeatureFlags.list_flag_group_overrides(flag),
               &(&1.group_key == "account_owners" and &1.enabled == true)
             )

      view |> element("#feature-flag-group-deny-account_owners") |> render_click()
      assert has_element?(view, "#feature-flag-group-deny-account_owners[aria-pressed='true']")

      assert Enum.any?(
               FeatureFlags.list_flag_group_overrides(flag),
               &(&1.group_key == "account_owners" and &1.enabled == false)
             )

      view |> element("#feature-flag-group-inherit-account_owners") |> render_click()
      assert has_element?(view, "#feature-flag-group-inherit-account_owners[aria-pressed='true']")

      refute Enum.any?(
               FeatureFlags.list_flag_group_overrides(flag),
               &(&1.group_key == "account_owners")
             )

      view |> element("#remove-feature-flag-group-legacy_beta") |> render_click()
      refute has_element?(view, "#feature-flag-group-legacy_beta")
      assert FeatureFlags.list_flag_group_overrides(flag) == []
    end

    test "evaluation simulator resolves combined user+account owner scope and shows rollout score",
         %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "sim_beta"})
      {:ok, _} = FeatureFlags.set_group_override(flag, "account_owners", true)

      account = account_fixture()
      owner = user_fixture()
      member = user_fixture()
      account_user_fixture(owner, account, :owner)
      account_user_fixture(member, account, :member)

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")

      view
      |> form("#feature-flag-evaluate-form",
        evaluate: %{slug: account.slug, email: owner.email}
      )
      |> render_submit()

      assert has_element?(view, "#feature-flag-evaluation-state", "On")
      assert has_element?(view, "#feature-flag-evaluation-result", "Owner")

      assert has_element?(
               view,
               "#feature-flag-evaluation-result",
               "Forced on by group: account_owners"
             )

      view
      |> form("#feature-flag-evaluate-form",
        evaluate: %{slug: account.slug, email: member.email}
      )
      |> render_submit()

      assert has_element?(view, "#feature-flag-evaluation-state", "Off")
      assert has_element?(view, "#feature-flag-evaluation-result", "Off globally")

      view
      |> form("#feature-flag-evaluate-form",
        evaluate: %{slug: account.slug, email: "missing@example.com"}
      )
      |> render_submit()

      assert has_element?(view, "#feature-flag-evaluate-form", "no user has this email")
      refute has_element?(view, "#feature-flag-evaluation-result")

      :ok = FeatureFlags.remove_group_override(flag, "account_owners")
      {:ok, _} = FeatureFlags.set_rollout(flag, :accounts, 2500)

      expected_score = Rollout.score(flag.name, :account, account.id)
      expected_score_str = Rollout.format_score(expected_score)
      expected_state = if expected_score < 2500, do: "On", else: "Off"

      view
      |> form("#feature-flag-evaluate-form", evaluate: %{slug: account.slug, email: ""})
      |> render_submit()

      assert has_element?(view, "#feature-flag-evaluation-state", expected_state)
      assert has_element?(view, "#feature-flag-evaluation-result", expected_score_str)
      assert has_element?(view, "#feature-flag-evaluation-result", "25% accounts rollout")
    end

    test "refuses Phase 2 Show mutations and simulator lookups if superadmin is revoked mid-session",
         %{
           conn: conn,
           user: admin
         } do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "guarded_phase2"})
      existing_user = user_fixture()
      other_user = user_fixture()
      {:ok, _} = FeatureFlags.set_user_override(flag, existing_user, true)

      Repo.insert!(%FlagGroup{
        feature_flag_id: flag.id,
        group_key: "legacy_group",
        enabled: true
      })

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")
      {:ok, _} = Accounts.set_superadmin(admin, false)

      html =
        view
        |> form("#feature-flag-rollout-form",
          rollout: %{rollout_type: "accounts", percentage: "25"}
        )
        |> render_submit()

      assert html =~ "not authorized"
      assert {:ok, %{rollout_type: :none}} = FeatureFlags.get_flag(flag.id)

      html =
        view
        |> form("#feature-flag-user-form", user: %{email: other_user.email, enabled: "true"})
        |> render_submit()

      assert html =~ "not authorized"
      refute FeatureFlags.enabled?(:guarded_phase2, other_user)

      nonexistent_user_html =
        view
        |> form("#feature-flag-user-form",
          user: %{email: "nonexistent@example.com", enabled: "true"}
        )
        |> render_submit()

      assert nonexistent_user_html =~ "not authorized"
      refute nonexistent_user_html =~ "no user has this email"

      eval_html =
        view
        |> form("#feature-flag-evaluate-form",
          evaluate: %{slug: "nonexistent-slug", email: "nonexistent@example.com"}
        )
        |> render_submit()

      assert eval_html =~ "not authorized"
      refute eval_html =~ "no account has this slug"
      refute eval_html =~ "no user has this email"
      refute has_element?(view, "#feature-flag-evaluation-result")

      assert view |> element("#flip-feature-flag-user-#{existing_user.id}") |> render_click() =~
               "not authorized"

      assert FeatureFlags.enabled?(:guarded_phase2, existing_user)

      assert view |> element("#remove-feature-flag-user-#{existing_user.id}") |> render_click() =~
               "not authorized"

      assert FeatureFlags.enabled?(:guarded_phase2, existing_user)

      assert view |> element("#feature-flag-group-allow-account_owners") |> render_click() =~
               "not authorized"

      refute Enum.any?(
               FeatureFlags.list_flag_group_overrides(flag),
               &(&1.group_key == "account_owners")
             )

      assert view |> element("#remove-feature-flag-group-legacy_group") |> render_click() =~
               "not authorized"

      assert Enum.any?(
               FeatureFlags.list_flag_group_overrides(flag),
               &(&1.group_key == "legacy_group")
             )
    end
  end

  describe "catalog lifecycle" do
    setup :register_and_log_in_superadmin

    test "omits catalog panel, filter bar, and lifecycle badges when no source is configured",
         %{conn: conn} do
      with_catalog_sources([])
      {:ok, flag} = FeatureFlags.create_flag(%{name: "adhoc_only", description: "Direct flag"})

      {:ok, index_view, index_html} = live(conn, ~p"/admin/feature-flags")
      refute has_element?(index_view, "#feature-flags-unconfigured")
      refute has_element?(index_view, "#feature-flags-filter")
      refute has_element?(index_view, "#feature-flag-adhoc-#{flag.id}")
      refute index_html =~ "Ad-hoc"
      refute index_html =~ "Past sunset"

      {:ok, show_view, _show_html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")
      refute has_element?(show_view, "#feature-flag-catalog-meta")
      refute has_element?(show_view, "#feature-flag-sunset-notice")
    end

    test "surfaces declared-but-unconfigured flags and configures one into Postgres", %{
      conn: conn
    } do
      with_catalog_sources([TestCatalogSource])
      {:ok, _} = FeatureFlags.create_flag(%{name: "ui_declared_configured"})
      {:ok, _} = FeatureFlags.create_flag(%{name: "ui_past_sunset"})

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")

      assert has_element?(
               view,
               "#feature-flag-unconfigured-ui_declared_unconfigured",
               "ui_declared_unconfigured"
             )

      assert has_element?(
               view,
               "#feature-flag-unconfigured-ui_declared_unconfigured",
               "Declared in code only."
             )

      assert has_element?(view, "#feature-flag-unconfigured-ui_declared_unconfigured", "growth")

      assert has_element?(
               view,
               "#feature-flag-unconfigured-ui_declared_unconfigured",
               "2099-06-30"
             )

      view |> element("#configure-feature-flag-ui_declared_unconfigured") |> render_click()

      assert {:ok, created} = FeatureFlags.get_flag_by_name("ui_declared_unconfigured")
      assert created.description == "Declared in code only."
      refute created.enabled

      refute has_element?(view, "#feature-flags-unconfigured")
      assert has_element?(view, "#feature-flag-#{created.id}", "ui_declared_unconfigured")
      assert has_element?(view, "#feature-flag-#{created.id}", "Declared in code only.")
    end

    test "renders Past sunset and Ad-hoc indicators and filters rows by lifecycle status", %{
      conn: conn
    } do
      with_catalog_sources([TestCatalogSource])
      {:ok, configured} = FeatureFlags.create_flag(%{name: "ui_declared_configured"})
      {:ok, past_sunset} = FeatureFlags.create_flag(%{name: "ui_past_sunset"})
      {:ok, adhoc} = FeatureFlags.create_flag(%{name: "ui_adhoc_flag"})

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")

      assert has_element?(view, "#feature-flags-filter")
      assert has_element?(view, "#feature-flag-past-sunset-#{past_sunset.id}", "Past sunset")
      assert has_element?(view, "#feature-flag-#{past_sunset.id}", "2020-01-01")
      assert has_element?(view, "#feature-flag-adhoc-#{adhoc.id}", "Ad-hoc")
      refute has_element?(view, "#feature-flag-past-sunset-#{configured.id}")
      refute has_element?(view, "#feature-flag-adhoc-#{configured.id}")

      view |> element("#feature-flags-filter-unregistered") |> render_click()
      assert has_element?(view, "#feature-flag-#{adhoc.id}")
      refute has_element?(view, "#feature-flag-#{configured.id}")
      refute has_element?(view, "#feature-flag-#{past_sunset.id}")

      view |> element("#feature-flags-filter-past_sunset") |> render_click()
      assert has_element?(view, "#feature-flag-#{past_sunset.id}")
      refute has_element?(view, "#feature-flag-#{configured.id}")
      refute has_element?(view, "#feature-flag-#{adhoc.id}")

      view |> element("#feature-flags-filter-configured") |> render_click()
      assert has_element?(view, "#feature-flag-#{configured.id}")
      refute has_element?(view, "#feature-flag-#{past_sunset.id}")
      refute has_element?(view, "#feature-flag-#{adhoc.id}")

      view |> element("#feature-flags-filter-all") |> render_click()
      assert has_element?(view, "#feature-flag-#{configured.id}")
      assert has_element?(view, "#feature-flag-#{past_sunset.id}")
      assert has_element?(view, "#feature-flag-#{adhoc.id}")
    end

    test "renders catalog metadata and past-sunset notice on Show", %{conn: conn} do
      with_catalog_sources([TestCatalogSource])
      {:ok, configured} = FeatureFlags.create_flag(%{name: "ui_declared_configured"})
      {:ok, past_sunset} = FeatureFlags.create_flag(%{name: "ui_past_sunset"})
      {:ok, adhoc} = FeatureFlags.create_flag(%{name: "ui_adhoc_flag"})

      {:ok, sunset_view, _html} = live(conn, ~p"/admin/feature-flags/#{past_sunset.id}")
      assert has_element?(sunset_view, "#feature-flag-catalog-meta", "Checkout")
      assert has_element?(sunset_view, "#feature-flag-catalog-meta", "platform")
      assert has_element?(sunset_view, "#feature-flag-catalog-meta", "2020-01-01")
      assert has_element?(sunset_view, "#feature-flag-sunset-notice", "2020-01-01")

      {:ok, configured_view, _html} = live(conn, ~p"/admin/feature-flags/#{configured.id}")
      assert has_element?(configured_view, "#feature-flag-catalog-meta", "Checkout")
      assert has_element?(configured_view, "#feature-flag-catalog-meta", "checkout")
      assert has_element?(configured_view, "#feature-flag-catalog-meta", "2099-12-31")
      refute has_element?(configured_view, "#feature-flag-sunset-notice")

      {:ok, adhoc_view, _html} = live(conn, ~p"/admin/feature-flags/#{adhoc.id}")
      refute has_element?(adhoc_view, "#feature-flag-catalog-meta")
      refute has_element?(adhoc_view, "#feature-flag-sunset-notice")
    end

    test "refuses configuring a declared flag if superadmin is revoked mid-session", %{
      conn: conn,
      user: admin
    } do
      with_catalog_sources([TestCatalogSource])

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")
      {:ok, _} = Accounts.set_superadmin(admin, false)

      html =
        view
        |> element("#configure-feature-flag-ui_declared_unconfigured")
        |> render_click()

      assert html =~ "not authorized"
      assert {:error, :not_found} = FeatureFlags.get_flag_by_name("ui_declared_unconfigured")
    end
  end
end
