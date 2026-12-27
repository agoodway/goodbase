defmodule GoodBaseWeb.NotificationUnsubscribeControllerTest do
  use GoodBaseWeb.ConnCase, async: true

  import Ecto.Query
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Accounts.AccountUser
  alias GoodBase.Notifications
  alias GoodBase.Repo
  alias GoodBaseWeb.NotificationLinks

  setup do
    %{user: user, account: account} = member_with_template_role("member")

    %{
      user: user,
      account: account,
      token: NotificationLinks.sign(user.id, account.id, "fixture:ping")
    }
  end

  defp email_pref(user, account, kind) do
    user
    |> account_scope_fixture(account)
    |> Notifications.preferences()
    |> Enum.find(&(&1.kind.name == kind))
    |> Map.fetch!(:email)
  end

  test "GET shows the confirm button and changes nothing", ctx do
    conn = get(build_conn(), ~p"/notifications/unsubscribe/#{ctx.token}")
    html = html_response(conn, 200)

    assert html =~ "unsubscribe-confirm"
    assert html =~ "Ping"
    assert email_pref(ctx.user, ctx.account, "fixture:ping").source == :default
  end

  test "POST turns off that kind's email in that account only", ctx do
    other_account = account_fixture()
    account_user_fixture(ctx.user, other_account)

    conn = post(build_conn(), ~p"/notifications/unsubscribe/#{ctx.token}")

    assert html_response(conn, 200) =~ "unsubscribe-settings-link"

    assert email_pref(ctx.user, ctx.account, "fixture:ping") == %{
             delivery: :off,
             source: :override
           }

    assert email_pref(ctx.user, ctx.account, "members:roles_changed").source == :default
    assert email_pref(ctx.user, other_account, "fixture:ping").source == :default
  end

  # LiveView reloads a page whose CSRF token isn't the session's, and the
  # layout mounts a LiveView on this one.
  test "the page's CSRF token is saved in the session, and POST needs none", ctx do
    for method <- [:get, :post] do
      conn =
        build_conn()
        |> put_private(:plug_skip_csrf_protection, false)
        |> dispatch(@endpoint, method, ~p"/notifications/unsubscribe/#{ctx.token}")

      [token] =
        conn
        |> html_response(200)
        |> LazyHTML.from_document()
        |> LazyHTML.query("meta[name=csrf-token]")
        |> LazyHTML.attribute("content")

      state = conn |> get_session("_csrf_token") |> Plug.CSRFProtection.dump_state_from_session()
      assert Plug.CSRFProtection.valid_state_and_csrf_token?(state, token)
    end
  end

  test "a tampered token changes nothing", ctx do
    other = user_fixture()
    account_user_fixture(other, ctx.account)
    [payload, rest] = String.split(ctx.token, ".", parts: 2)
    tampered = String.reverse(payload) <> "." <> rest

    conn = post(build_conn(), ~p"/notifications/unsubscribe/#{tampered}")
    assert html_response(conn, 400) =~ "This link has expired"
    assert email_pref(ctx.user, ctx.account, "fixture:ping").source == :default
    assert email_pref(other, ctx.account, "fixture:ping").source == :default
  end

  test "an expired token is refused", ctx do
    expired =
      Phoenix.Token.sign(
        GoodBaseWeb.Endpoint,
        "notification unsubscribe",
        %{"u" => ctx.user.id, "a" => ctx.account.id, "k" => "fixture:ping"},
        signed_at: System.system_time(:second) - 366 * 86_400
      )

    assert get(build_conn(), ~p"/notifications/unsubscribe/#{expired}") |> html_response(400)
    assert post(build_conn(), ~p"/notifications/unsubscribe/#{expired}") |> html_response(400)
    assert email_pref(ctx.user, ctx.account, "fixture:ping").source == :default
  end

  test "a removed member's link is refused", ctx do
    Repo.delete_all(
      from(au in AccountUser,
        where: au.user_id == ^ctx.user.id and au.account_id == ^ctx.account.id
      )
    )

    conn = post(build_conn(), ~p"/notifications/unsubscribe/#{ctx.token}")
    assert html_response(conn, 400) =~ "This link has expired"
  end

  test "the email's unsubscribe URL routes here and unsubscribes that kind", ctx do
    path =
      NotificationLinks.unsubscribe_url(ctx.user.id, ctx.account.id, "fixture:ping")
      |> URI.parse()
      |> Map.fetch!(:path)

    assert build_conn() |> get(path) |> html_response(200) =~ "Ping"
    assert build_conn() |> post(path) |> html_response(200) =~ "unsubscribe-settings-link"

    assert email_pref(ctx.user, ctx.account, "fixture:ping") == %{
             delivery: :off,
             source: :override
           }
  end

  describe "digest links" do
    defp digest(user, account),
      do: user |> account_scope_fixture(account) |> Notifications.digest_schedule()

    defp digest_token(user, account), do: NotificationLinks.sign_digest(user.id, account.id)

    test "GET asks and changes nothing", ctx do
      html =
        build_conn()
        |> get(~p"/notifications/unsubscribe/#{digest_token(ctx.user, ctx.account)}")
        |> html_response(200)

      assert html =~ "Stop digest emails?"
      assert html =~ ctx.account.name
      assert %{active: false, enabled: true} = digest(ctx.user, ctx.account)
    end

    test "POST turns digests off in that account only", ctx do
      other = account_fixture()
      account_user_fixture(ctx.user, other)

      html =
        build_conn()
        |> post(~p"/notifications/unsubscribe/#{digest_token(ctx.user, ctx.account)}")
        |> html_response(200)

      assert html =~ "Digest emails are off"
      assert html =~ "unsubscribe-settings-link"
      assert %{active: true, enabled: false} = digest(ctx.user, ctx.account)
      assert %{active: false, enabled: true} = digest(ctx.user, other)
      assert email_pref(ctx.user, ctx.account, "fixture:ping").source == :default
    end

    test "a stored schedule keeps its fields when turned off", ctx do
      {:ok, _} =
        ctx.user
        |> account_scope_fixture(ctx.account)
        |> Notifications.update_digest_schedule(%{"cadence" => "daily", "send_time" => "09:15"})

      post(build_conn(), ~p"/notifications/unsubscribe/#{digest_token(ctx.user, ctx.account)}")

      assert %{enabled: false, cadence: :daily, send_time: ~T[09:15:00]} =
               digest(ctx.user, ctx.account)
    end

    test "a link for an account the user is not in changes nothing", ctx do
      other = account_fixture()
      token = digest_token(ctx.user, other)

      assert post(build_conn(), ~p"/notifications/unsubscribe/#{token}") |> html_response(400)
      assert Repo.aggregate(GoodBase.Notifications.DigestSchedule, :count) == 0
    end

    test "a token naming both a kind and the digest is refused", ctx do
      token =
        Phoenix.Token.sign(GoodBaseWeb.Endpoint, "notification unsubscribe", %{
          "u" => ctx.user.id,
          "a" => ctx.account.id,
          "k" => "fixture:ping",
          "d" => true
        })

      assert NotificationLinks.verify(token) == :error
      assert post(build_conn(), ~p"/notifications/unsubscribe/#{token}") |> html_response(400)
      assert email_pref(ctx.user, ctx.account, "fixture:ping").source == :default
    end

    test "the digest email's URL routes here and turns digests off for that user and account",
         ctx do
      path =
        NotificationLinks.digest_unsubscribe_url(ctx.user.id, ctx.account.id)
        |> URI.parse()
        |> Map.fetch!(:path)

      assert build_conn() |> get(path) |> html_response(200) =~ "Stop digest emails?"
      assert build_conn() |> post(path) |> html_response(200) =~ "Digest emails are off"
      assert %{active: true, enabled: false} = digest(ctx.user, ctx.account)
    end
  end
end
