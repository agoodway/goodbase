defmodule GoodBaseWeb.NotificationsApiTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.NotificationsFixtures

  alias GoodBase.Accounts
  alias GoodBase.Notifications
  alias GoodBase.Repo

  @spec_mod GoodBaseWeb.ApiSpec

  setup do
    user = user_fixture()
    account = account_fixture()
    account_user = account_user_fixture(user, account, :member)
    %{user: user, account: account, account_user: account_user}
  end

  defp api(conn, ctx, scopes \\ ["api:read", "api:write"]) do
    {:ok, {_key, token}} =
      Accounts.create_api_key(ctx.account_user, %{name: "Key", scopes: scopes})

    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  defp assert_schema(body, name),
    do: OpenApiSpex.TestAssertions.assert_schema(body, name, @spec_mod.spec())

  defp ago(s), do: DateTime.add(DateTime.utc_now(), -s, :second)

  describe "GET /api/v1/me/notifications" do
    test "lists the caller's notifications with absolute paths", %{conn: conn} = ctx do
      old =
        notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(60), params: %{"n" => 1}})

      new =
        notification_fixture(ctx.user, ctx.account, %{
          subject_type: "thing",
          subject_id: "9",
          params: %{"n" => 2}
        })

      body = conn |> api(ctx) |> get("/api/v1/me/notifications") |> json_response(200)
      assert_schema(body, "NotificationListResponse")

      assert [%{"id" => id1, "title" => "Ping 2"} = first, %{"id" => id2}] = body["data"]
      assert [id1, id2] == [new.id, old.id]
      assert first["subject"] == %{"type" => "thing", "id" => "9"}
      assert first["kind_label"] == "Ping"
      assert first["path"] =~ ~r{^https?://.+/dashboard/accounts/#{ctx.account.slug}$}
      assert body["next_after"] == nil
    end

    test "pages with limit and after", %{conn: conn} = ctx do
      for i <- 1..3, do: notification_fixture(ctx.user, ctx.account, %{inserted_at: ago(i)})

      page1 = conn |> api(ctx) |> get("/api/v1/me/notifications?limit=2") |> json_response(200)
      assert length(page1["data"]) == 2
      assert page1["next_after"]

      page2 =
        build_conn()
        |> api(ctx)
        |> get("/api/v1/me/notifications?limit=2&after=#{page1["next_after"]}")
        |> json_response(200)

      assert length(page2["data"]) == 1
      assert page2["next_after"] == nil
    end

    test "422 for a bad parameter or unknown kind", %{conn: conn} = ctx do
      for query <- ["unread=maybe", "limit=0", "limit=x", "kind=nope:nope", "after=x"] do
        body =
          build_conn()
          |> api(ctx)
          |> get("/api/v1/me/notifications?#{query}")
          |> json_response(422)

        assert_schema(body, "ValidationErrorResponse")
      end

      assert conn |> api(ctx) |> get("/api/v1/me/notifications?unread=true") |> json_response(200)
    end

    test "404 for another user's notification as after", %{conn: conn} = ctx do
      other = user_fixture()
      account_user_fixture(other, ctx.account)
      theirs = notification_fixture(other, ctx.account)

      conn |> api(ctx) |> get("/api/v1/me/notifications?after=#{theirs.id}") |> json_response(404)
    end
  end

  describe "POST /api/v1/me/notifications/read" do
    test "marks the caller's own and ignores others", %{conn: conn} = ctx do
      other = user_fixture()
      account_user_fixture(other, ctx.account)
      theirs = notification_fixture(other, ctx.account)
      mine = notification_fixture(ctx.user, ctx.account)

      body =
        conn
        |> api(ctx)
        |> post("/api/v1/me/notifications/read", Jason.encode!(%{ids: [mine.id, theirs.id]}))
        |> json_response(200)

      assert_schema(body, "NotificationReadResponse")
      assert body == %{"data" => %{"read_count" => 1}}
      assert Repo.reload(theirs).read_at == nil
    end

    test "all: true marks everything", %{conn: conn} = ctx do
      for _ <- 1..2, do: notification_fixture(ctx.user, ctx.account)

      assert conn
             |> api(ctx)
             |> post("/api/v1/me/notifications/read", Jason.encode!(%{all: true}))
             |> json_response(200) == %{"data" => %{"read_count" => 2}}
    end

    test "422 for both, neither or a bad shape", %{conn: _conn} = ctx do
      for body <- [
            %{},
            %{ids: [Ecto.UUID.generate()], all: true},
            %{all: false},
            %{ids: "x"},
            %{ids: []}
          ] do
        build_conn()
        |> api(ctx)
        |> post("/api/v1/me/notifications/read", Jason.encode!(body))
        |> json_response(422)
      end
    end

    test "403 for a read-only key", %{conn: conn} = ctx do
      conn
      |> api(ctx, ["api:read"])
      |> post("/api/v1/me/notifications/read", Jason.encode!(%{all: true}))
      |> json_response(403)
    end
  end

  describe "GET /api/v1/notification-kinds" do
    test "lists the kinds with whether the caller may receive them", %{conn: conn} = ctx do
      body = conn |> api(ctx) |> get("/api/v1/notification-kinds") |> json_response(200)
      assert_schema(body, "NotificationKindListResponse")

      by_name = Map.new(body["data"], &{&1["name"], &1})
      assert by_name["fixture:ping"]["allowed"] == true
      assert by_name["members:joined"]["allowed"] == false
      assert by_name["members:joined"]["permission"] == "members:invite"
      assert by_name["members:added"]["defaults"] == %{"in_app" => "immediate", "email" => "off"}
      assert by_name["members:added"]["source"] == "Members"
    end
  end

  describe "/api/v1/me/notification-preferences" do
    test "GET shows defaults; PATCH changes and resets", %{conn: conn} = ctx do
      body = conn |> api(ctx) |> get("/api/v1/me/notification-preferences") |> json_response(200)
      assert_schema(body, "NotificationPreferencesResponse")
      ping = Enum.find(body["data"], &(&1["kind"] == "fixture:ping"))
      assert ping["email"] == %{"delivery" => "immediate", "source" => "default"}

      body =
        build_conn()
        |> api(ctx)
        |> patch(
          "/api/v1/me/notification-preferences",
          Jason.encode!(%{entries: [%{kind: "fixture:ping", channel: "email", delivery: "off"}]})
        )
        |> json_response(200)

      assert_schema(body, "NotificationPreferencesResponse")
      ping = Enum.find(body["data"], &(&1["kind"] == "fixture:ping"))
      assert ping["email"] == %{"delivery" => "off", "source" => "override"}

      body =
        build_conn()
        |> api(ctx)
        |> patch(
          "/api/v1/me/notification-preferences",
          Jason.encode!(%{entries: [%{kind: "fixture:ping", channel: "email", delivery: nil}]})
        )
        |> json_response(200)

      ping = Enum.find(body["data"], &(&1["kind"] == "fixture:ping"))
      assert ping["email"]["source"] == "default"
    end

    test "PATCH with one bad entry applies nothing", %{conn: conn} = ctx do
      body =
        conn
        |> api(ctx)
        |> patch(
          "/api/v1/me/notification-preferences",
          Jason.encode!(%{
            entries: [
              %{kind: "fixture:ping", channel: "email", delivery: "off"},
              %{kind: "nope:nope", channel: "email", delivery: "off"}
            ]
          })
        )
        |> json_response(422)

      assert_schema(body, "ValidationErrorResponse")
      assert [%{"index" => 1, "field" => "kind"}] = body["errors"]["entries"]

      scope = GoodBase.AuthorizationFixtures.account_scope_fixture(ctx.user, ctx.account)
      ping = Enum.find(Notifications.preferences(scope), &(&1.kind.name == "fixture:ping"))
      assert ping.email.source == :default
    end

    test "PATCH without entries is 422; a read-only key is 403", %{conn: conn} = ctx do
      conn
      |> api(ctx)
      |> patch("/api/v1/me/notification-preferences", Jason.encode!(%{}))
      |> json_response(422)

      build_conn()
      |> api(ctx, ["api:read"])
      |> patch("/api/v1/me/notification-preferences", Jason.encode!(%{entries: []}))
      |> json_response(403)
    end
  end

  describe "/api/v1/me/notification-digest" do
    defp patch_digest(conn, ctx, body, scopes \\ ["api:read", "api:write"]),
      do: conn |> api(ctx, scopes) |> patch("/api/v1/me/notification-digest", Jason.encode!(body))

    test "GET returns the default without saving it", %{conn: conn} = ctx do
      body = conn |> api(ctx) |> get("/api/v1/me/notification-digest") |> json_response(200)

      assert_schema(body, "NotificationDigestResponse")

      assert %{
               "cadence" => "weekdays",
               "weekday" => 1,
               "send_time" => "07:00",
               "time_zone" => "Etc/UTC",
               "enabled" => true,
               "active" => false
             } = body["data"]

      assert Repo.aggregate(GoodBase.Notifications.DigestSchedule, :count) == 0
    end

    test "PATCH changes only the fields given", %{conn: conn} = ctx do
      body = conn |> patch_digest(ctx, %{time_zone: "America/New_York"}) |> json_response(200)

      assert_schema(body, "NotificationDigestResponse")

      assert %{
               "cadence" => "weekdays",
               "send_time" => "07:00",
               "time_zone" => "America/New_York",
               "active" => true,
               "next_send_at" => next
             } = body["data"]

      {:ok, next, 0} = DateTime.from_iso8601(next)
      local = DateTime.shift_zone!(next, "America/New_York")
      assert {local.hour, local.minute} == {7, 0}
    end

    test "PATCH turns digests off and on", ctx do
      assert %{"data" => %{"enabled" => false}} =
               build_conn() |> patch_digest(ctx, %{enabled: false}) |> json_response(200)

      assert %{"data" => %{"enabled" => true}} =
               build_conn() |> patch_digest(ctx, %{enabled: true}) |> json_response(200)
    end

    test "PATCH sets a weekly schedule", ctx do
      body =
        build_conn()
        |> patch_digest(ctx, %{
          cadence: "weekly",
          weekday: 5,
          send_time: "16:00",
          time_zone: "America/Chicago"
        })
        |> json_response(200)

      assert %{"cadence" => "weekly", "weekday" => 5, "send_time" => "16:00"} = body["data"]
    end

    for {body, field} <- [
          {%{time_zone: "Mars/Olympus"}, "time_zone"},
          {%{send_time: "07:10"}, "send_time"},
          {%{cadence: "hourly"}, "cadence"},
          {%{weekday: 8}, "weekday"},
          {%{enabled: "sometimes"}, "enabled"}
        ] do
      test "PATCH #{inspect(body)} is 422", ctx do
        response =
          build_conn() |> patch_digest(ctx, unquote(Macro.escape(body))) |> json_response(422)

        assert_schema(response, "ValidationErrorResponse")
        assert Map.has_key?(response["errors"], unquote(field))
        assert Repo.aggregate(GoodBase.Notifications.DigestSchedule, :count) == 0
      end
    end

    test "a read-only key cannot PATCH", ctx do
      build_conn() |> patch_digest(ctx, %{enabled: false}, ["api:read"]) |> json_response(403)
    end
  end
end
