defmodule GoodBase.Analytics.AccountTrackingTest do
  # Not async: GoodAnalytics' processes share the test's connection.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBase.Analytics

  setup do
    [account, other] = [account_fixture(), account_fixture()]
    [admin, member] = [user_fixture(), user_fixture()]
    account_user_fixture(admin, account, :admin)
    account_user_fixture(admin, other, :admin)
    account_user_fixture(member, account, :member)
    %{account: account, other: other, admin: admin, member: member}
  end

  # {type, name, path, user ID} of a workspace's events, oldest first.
  defp events(workspace_id) do
    for event <- Enum.sort_by(GoodAnalytics.list_events(workspace_id), & &1.inserted_at, DateTime) do
      visitor = GoodAnalytics.get_visitor(event.visitor_id)
      {event.event_type, event.event_name, event.path, visitor.person_external_id}
    end
  end

  # The app workspace's events, without the sign-up leads the fixtures' users
  # bring (see GoodBase.Analytics.Identity).
  defp app_events,
    do: Enum.reject(events(Analytics.app_workspace_id()), &match?({"lead", _, _, _}, &1))

  # A custom event carries no URL; compare its type, name and user.
  defp named(events), do: for({type, name, _path, user_id} <- events, do: {type, name, user_id})

  defp account_path(account, rest \\ ""), do: "/dashboard/accounts/#{account.slug}#{rest}"

  describe "an account page" do
    test "records a member's view once, in that account only", c do
      {:ok, _view, _html} = c.conn |> log_in_user(c.member) |> live(account_path(c.account))

      assert events(c.account.id) == [{"pageview", nil, account_path(c.account), c.member.id}]
      assert events(c.other.id) == []
      assert app_events() == []
    end

    test "records every LiveView navigation", c do
      {:ok, view, _html} =
        c.conn |> log_in_user(c.admin) |> live(account_path(c.account, "/users"))

      render_patch(view, account_path(c.account, "/users/new"))

      assert Enum.map(events(c.account.id), &elem(&1, 2)) == [
               account_path(c.account, "/users"),
               account_path(c.account, "/users/new")
             ]
    end

    test "records nothing for a session that impersonates a member", c do
      {:ok, _view, _html} = c |> impersonating() |> live(account_path(c.account))

      assert events(c.account.id) == []
    end
  end

  defp custom_events(workspace_id) do
    for %{event_type: "custom"} = event <- GoodAnalytics.list_events(workspace_id) do
      {event.event_name, event.properties, event.path,
       GoodAnalytics.get_visitor(event.visitor_id).person_external_id}
    end
  end

  defp post_beacon(conn, payload) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post("/ga/t/event", Jason.encode!(payload))
  end

  defp impersonating(c) do
    conn = log_in_user(build_conn(), c.admin)

    {:ok, _row} =
      Impersonation.start(account_scope_fixture(c.admin, c.account), c.member.id,
        session_token_id: Accounts.session_token_id(get_session(conn, :user_token))
      )

    conn
  end

  describe "an analytics:track push" do
    test "records the event, its properties and page in the app and the account", c do
      {:ok, view, _html} =
        c.conn |> log_in_user(c.member) |> live(account_path(c.account, "/notifications"))

      render_hook(view, "analytics:track", %{
        "name" => " report_exported ",
        "format" => "csv",
        "nested" => %{"dropped" => true}
      })

      expected = [
        {"report_exported", %{"format" => "csv"}, account_path(c.account, "/notifications"),
         c.member.id}
      ]

      assert custom_events(c.account.id) == expected
      assert custom_events(Analytics.app_workspace_id()) == expected
    end

    test "ignores an event without a usable name, and the page keeps working", c do
      {:ok, view, _html} = c.conn |> log_in_user(c.member) |> live(account_path(c.account))

      render_hook(view, "analytics:track", %{"name" => "  "})
      render_hook(view, "analytics:track", %{"format" => "csv"})

      assert render(view) =~ "dashboard"
      assert custom_events(c.account.id) == []
    end
  end

  describe "a browser custom event" do
    setup c do
      %{
        payload: %{
          event_type: "custom",
          event_name: "chart_zoomed",
          properties: %{"range" => "7d"},
          url: "https://app.test" <> account_path(c.account, "/users")
        }
      }
    end

    test "from a member on an account page is copied into that account", c do
      c.conn |> log_in_user(c.member) |> post_beacon(c.payload)

      assert custom_events(c.account.id) == [
               {"chart_zoomed", %{"range" => "7d"}, account_path(c.account, "/users"),
                c.member.id}
             ]

      assert [{"chart_zoomed", %{"range" => "7d"}, _path, _visitor}] =
               custom_events(Analytics.app_workspace_id())
    end

    test "names no account its sender isn't a member of", c do
      c.conn
      |> log_in_user(c.member)
      |> post_beacon(%{c.payload | url: "https://app.test" <> account_path(c.other)})

      assert custom_events(c.other.id) == []
    end

    test "is not copied without a session or while impersonating", c do
      post_beacon(c.conn, c.payload)
      c |> impersonating() |> post_beacon(c.payload)

      assert custom_events(c.account.id) == []
      assert length(custom_events(Analytics.app_workspace_id())) == 2
    end

    test "a page view is not copied: the account hook records those", c do
      c.conn |> log_in_user(c.member) |> post_beacon(%{c.payload | event_type: "pageview"})

      assert events(c.account.id) == []
    end
  end

  describe "track/3" do
    test "records into the app workspace and the scope's account", c do
      :ok = Analytics.track(account_scope_fixture(c.member, c.account), "report_exported")

      expected = [{"custom", "report_exported", c.member.id}]
      assert named(app_events()) == expected
      assert named(events(c.account.id)) == expected
      assert events(c.other.id) == []
    end

    test "records into the app workspace only without an account", c do
      :ok = Analytics.track(Scope.for_user(c.member), "settings_opened")

      assert named(app_events()) == [
               {"custom", "settings_opened", c.member.id}
             ]
    end

    test "records nothing for an impersonated scope", c do
      scope = %{account_scope_fixture(c.member, c.account) | impersonator: %{user: c.admin}}

      :ok = Analytics.track(scope, "report_exported")

      assert app_events() == []
      assert events(c.account.id) == []
    end
  end
end
