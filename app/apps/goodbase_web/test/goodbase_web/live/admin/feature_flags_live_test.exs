defmodule GoodBaseWeb.Admin.FeatureFlagsLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.FeatureFlags

  describe "access" do
    test "signed-out users go to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/admin/feature-flags")
    end

    test "non-superadmins get a 404", %{conn: conn} do
      %{conn: conn} = register_and_log_in_user(%{conn: conn})
      assert_error_sent 404, fn -> get(conn, ~p"/admin/feature-flags") end
    end
  end

  describe "page" do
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

      view |> element("#feature-flag-switch-#{flag.id}") |> render_click()
      assert FeatureFlags.enabled?(:new_checkout)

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

    test "adds an account by slug, rejects an unknown slug, and removes it", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      account = account_fixture()
      other = account_fixture()
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags/#{flag.id}")
      assert has_element?(view, "#feature-flag-accounts-empty")

      view
      |> form("#feature-flag-account-form", account: %{slug: "no-such-account"})
      |> render_submit()

      assert has_element?(view, "#feature-flag-account-form", "no account has this slug")

      view
      |> form("#feature-flag-account-form", account: %{slug: " #{account.slug} "})
      |> render_submit()

      assert has_element?(view, "#feature-flag-account-#{account.id}", account.name)
      assert FeatureFlags.enabled?(:beta, account)
      refute FeatureFlags.enabled?(:beta, other)

      view |> element("#remove-feature-flag-account-#{account.id}") |> render_click()
      refute FeatureFlags.enabled?(:beta, account)
      assert has_element?(view, "#feature-flag-accounts-empty")
    end

    test "the index shows how many accounts a flag is on for", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      {:ok, _account} = FeatureFlags.add_account(flag, account_fixture())
      {:ok, _account} = FeatureFlags.add_account(flag, account_fixture())

      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")
      assert has_element?(view, "#feature-flag-accounts-#{flag.id}", "2 accounts")
    end

    test "an unknown flag id is a 404", %{conn: conn} do
      assert_error_sent 404, fn -> get(conn, ~p"/admin/feature-flags/#{Ecto.UUID.generate()}") end
      assert_error_sent 404, fn -> get(conn, ~p"/admin/feature-flags/not-an-id") end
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

    test "an event for a flag deleted meanwhile shows an error", %{conn: conn} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      {:ok, view, _html} = live(conn, ~p"/admin/feature-flags")
      {:ok, _flag} = FeatureFlags.delete_flag(flag)

      assert render_click(view, "set_enabled", %{"id" => flag.id, "enabled" => "true"}) =~
               "Flag not found."

      assert has_element?(view, "#feature-flags-empty")
    end
  end
end
