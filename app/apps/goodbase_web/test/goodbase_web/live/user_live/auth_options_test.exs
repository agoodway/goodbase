defmodule GoodBaseWeb.UserLive.AuthOptionsTest do
  # Settings cache and Application env for pluggable login methods are shared per node.
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Accounts.User
  alias GoodBase.Settings
  alias GoodBase.Settings.{Cache, Catalog}

  defmodule DemoLinkSso do
    use GoodBase.Auth.LoginMethod

    @impl true
    def key, do: "demo_sso"

    @impl true
    def label, do: "Demo SSO"

    @impl true
    def default_enabled?, do: false

    @impl true
    def login_path, do: "/auth/demo-sso"

    @impl true
    def icon, do: "hero-globe-alt"

    @impl true
    def supports_sudo?, do: true
  end

  defmodule DemoComponentMethod do
    use GoodBase.Auth.LoginMethod
    use Phoenix.Component

    @impl true
    def key, do: "demo_passkey"

    @impl true
    def label, do: "Demo Passkey"

    @impl true
    def default_enabled?, do: false

    @impl true
    def component, do: {__MODULE__, :login_widget}

    @impl true
    def supports_sudo?, do: false

    def login_widget(assigns) do
      ~H"""
      <div id="demo-passkey-widget" data-reauth={to_string(@reauthenticating?)}>
        Passkey widget for {@email || "guest"}
      </div>
      """
    end
  end

  defmodule DemoUnreadySso do
    use GoodBase.Auth.LoginMethod

    @impl true
    def key, do: "demo_unready"

    @impl true
    def label, do: "Unready SSO"

    @impl true
    def default_enabled?, do: false

    @impl true
    def login_path, do: "/auth/unready"

    @impl true
    def ready?, do: false
  end

  setup do
    prev_auth = Application.get_env(:goodbase, GoodBase.Auth)

    on_exit(fn ->
      Enum.each(Catalog.grouped(), fn {_source, settings} ->
        Enum.each(settings, &Cache.delete(&1.key))
      end)

      case prev_auth do
        nil -> Application.delete_env(:goodbase, GoodBase.Auth)
        val -> Application.put_env(:goodbase, GoodBase.Auth, val)
      end

      Enum.each(Catalog.grouped(), fn {_source, settings} ->
        Enum.each(settings, &Cache.delete(&1.key))
      end)
    end)

    admin = user_fixture() |> set_password()
    %{admin_scope: user_scope_fixture(admin)}
  end

  describe "while email is disabled" do
    setup do
      mailer = Application.fetch_env!(:goodbase, GoodBase.Mailer)
      disabled = Keyword.put(mailer, :adapter, Swoosh.Adapters.Logger)
      GoodBase.TestEnv.put_env_on_exit(:goodbase, GoodBase.Mailer, disabled)
    end

    test "registration replaces the email link form with a notice and keeps other login methods",
         %{conn: conn, admin_scope: scope} do
      Application.put_env(:goodbase, GoodBase.Auth, methods: [DemoLinkSso])
      assert :ok = Settings.put("auth:method_demo_sso_enabled", "true", scope)

      {:ok, lv, _html} = live(conn, ~p"/users/register")
      assert has_element?(lv, "#registration-email-unavailable")
      refute has_element?(lv, "#registration_form")
      assert has_element?(lv, "#login_method_demo_sso")
    end

    test "registration allows password sign-up until it needs a confirmation email",
         %{conn: conn, admin_scope: scope} do
      assert :ok =
               Settings.put_many(
                 [
                   {"auth:magic_link_enabled", "false"},
                   {"auth:require_email_confirmation", "false"}
                 ],
                 scope
               )

      {:ok, lv, _html} = live(conn, ~p"/users/register")
      refute has_element?(lv, "#registration-email-unavailable")

      assert :ok = Settings.put("auth:require_email_confirmation", "true", scope)
      email = unique_user_email()

      lv
      |> form("#registration_form",
        user: %{
          email: email,
          password: valid_user_password(),
          password_confirmation: valid_user_password()
        }
      )
      |> render_submit()

      assert has_element?(lv, "#registration-email-unavailable")
      refute has_element?(lv, "#registration_form")
      refute Accounts.get_user_by_email(email)
    end

    test "login drops the email link form and keeps password login", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/log-in")
      assert has_element?(lv, "#email-link-unavailable")
      refute has_element?(lv, "#login_form_magic")
      assert has_element?(lv, "#login_form_password")
      refute has_element?(lv, "#no-login-methods-notice")
    end

    test "login does not mention email links that an admin turned off",
         %{conn: conn, admin_scope: scope} do
      assert :ok = Settings.put("auth:magic_link_enabled", "false", scope)
      {:ok, lv, _html} = live(conn, ~p"/users/log-in")
      refute has_element?(lv, "#email-link-unavailable")
    end

    test "password reset, confirmation and email change explain why they are unavailable",
         %{conn: conn} do
      {:ok, reset, html} = live(conn, ~p"/users/reset-password")
      assert has_element?(reset, "#reset-email-unavailable")
      refute has_element?(reset, "#forgot_password_form")
      refute html =~ "send a password reset link"

      {:ok, confirm, _html} = live(conn, ~p"/users/confirm")
      assert has_element?(confirm, "#confirmation-email-unavailable")
      refute has_element?(confirm, "#resend_confirmation_form")

      user = user_fixture()
      {:ok, settings, _html} = conn |> log_in_user(user) |> live(~p"/users/settings")
      assert has_element?(settings, "#email-change-unavailable", user.email)
      refute has_element?(settings, "#email_form")
      assert has_element?(settings, "#password_form")

      {:ok, login, _} = live(conn, ~p"/users/log-in")
      pending = unconfirmed_user_fixture()
      tokens = Accounts.UserToken
      before = GoodBase.Repo.aggregate(tokens, :count)

      for {view, event, email} <- [
            {login, "submit_magic", user.email},
            {reset, "send_reset", user.email},
            {confirm, "send_confirmation", pending.email},
            {settings, "update_email", unique_user_email()}
          ] do
        render_submit(view, event, %{"user" => %{"email" => email}})
        assert GoodBase.Repo.aggregate(tokens, :count) == before
      end
    end
  end

  describe "login page method combinations and pluggable methods" do
    test "magic-link-only hides password UI, forgot password, settings password panel, and blocks password POSTs",
         %{conn: conn, admin_scope: scope} do
      assert :ok = Settings.put("auth:password_enabled", "false", scope)

      {:ok, lv, html} = live(conn, ~p"/users/log-in")
      assert has_element?(lv, "#login_form_magic")
      refute has_element?(lv, "#login_form_password")
      refute has_element?(lv, "#forgot-password-link")
      assert html =~ "Log in with email"

      # Controller rejects direct password login POST
      user = user_fixture() |> set_password()

      post_conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      assert redirected_to(post_conn) == ~p"/users/log-in"

      assert Phoenix.Flash.get(post_conn.assigns.flash, :error) =~
               "Password login is currently disabled"

      # Magic link confirmation hides the "If you prefer passwords" notice
      unconfirmed = unconfirmed_user_fixture()

      token =
        extract_user_token(fn url ->
          Accounts.deliver_login_instructions(unconfirmed, url)
        end)

      {:ok, _confirm_lv, confirm_html} = live(conn, ~p"/users/log-in/#{token}")
      refute confirm_html =~ "If you prefer passwords"

      # User settings hides the Password panel and blocks POST /users/update-password
      authed_conn = log_in_user(conn, user)
      {:ok, settings_lv, settings_html} = live(authed_conn, ~p"/users/settings")
      refute has_element?(settings_lv, "#password_form")
      assert settings_html =~ "Manage your preferences and email address."

      update_conn =
        post(authed_conn, ~p"/users/update-password", %{
          "user" => %{
            "email" => user.email,
            "password" => "new valid password 123!",
            "password_confirmation" => "new valid password 123!"
          }
        })

      assert redirected_to(update_conn) == ~p"/users/settings"

      assert Phoenix.Flash.get(update_conn.assigns.flash, :error) =~
               "Password login is currently disabled"

      # Forgot/reset password routes redirect to /users/log-in
      assert {:error, {:redirect, %{to: "/users/log-in"}}} =
               live(conn, ~p"/users/reset-password")
    end

    test "password-only hides email link UI, shows forgot password link, and blocks magic link login",
         %{conn: conn, admin_scope: scope} do
      assert :ok = Settings.put("auth:magic_link_enabled", "false", scope)

      {:ok, lv, _html} = live(conn, ~p"/users/log-in")
      refute has_element?(lv, "#login_form_magic")
      assert has_element?(lv, "#login_form_password")
      assert has_element?(lv, "#forgot-password-link")

      # Direct GET /users/log-in/:token redirects when magic links are disabled
      user = user_fixture()
      {token, _hashed} = generate_user_magic_link_token(user)

      assert {:error, {:live_redirect, %{to: "/users/log-in", flash: %{"error" => msg}}}} =
               live(conn, ~p"/users/log-in/#{token}")

      assert msg =~ "Email link login is currently disabled"

      # Direct POST /users/log-in with magic link token is rejected
      post_conn = post(conn, ~p"/users/log-in", %{"user" => %{"token" => token}})
      assert redirected_to(post_conn) == ~p"/users/log-in"

      assert Phoenix.Flash.get(post_conn.assigns.flash, :error) =~
               "Email link login is currently disabled"
    end

    test "renders enabled ready pluggable link and component methods and filters sudo reauthentication",
         %{conn: conn, admin_scope: scope} do
      Application.put_env(:goodbase, GoodBase.Auth,
        methods: [DemoLinkSso, DemoComponentMethod, DemoUnreadySso]
      )

      assert :ok =
               Settings.put_many(
                 [
                   {"auth:method_demo_sso_enabled", "true"},
                   {"auth:method_demo_passkey_enabled", "true"},
                   {"auth:method_demo_unready_enabled", "true"}
                 ],
                 scope
               )

      {:ok, lv, html} = live(conn, ~p"/users/log-in")
      assert has_element?(lv, "#pluggable_login_methods")
      assert html =~ "Other ways to sign in"
      assert has_element?(lv, ~s|#login_method_demo_sso[href="/auth/demo-sso"]|)
      assert has_element?(lv, "#demo-passkey-widget")
      refute has_element?(lv, "#login_method_demo_unready")

      {:ok, registration, _} = live(conn, ~p"/users/register")
      assert has_element?(registration, ~s|#login_method_demo_sso[href="/auth/demo-sso"]|)
      assert has_element?(registration, "#demo-passkey-widget")
      refute has_element?(registration, "#login_method_demo_unready")

      # During sudo reauthentication, only supports_sudo?: true methods render
      user = user_fixture()
      {:ok, sudo_lv, _html} = conn |> log_in_user(user) |> live(~p"/users/log-in")
      assert has_element?(sudo_lv, "#login_method_demo_sso")
      refute has_element?(sudo_lv, "#demo-passkey-widget")

      # SSO-only mode titles the panel "Single sign-on" and hides Register links
      assert :ok =
               Settings.put_many(
                 [
                   {"auth:magic_link_enabled", "false"},
                   {"auth:password_enabled", "false"}
                 ],
                 scope
               )

      {:ok, sso_lv, sso_html} = live(conn, ~p"/users/log-in")
      assert sso_html =~ "Single sign-on"
      refute has_element?(sso_lv, "#login_form_magic")
      refute has_element?(sso_lv, "#login_form_password")
      refute has_element?(sso_lv, "#register-link")
    end

    test "shows safe fallback notice if boot config leaves zero login methods enabled", %{
      conn: conn
    } do
      Application.put_env(:goodbase, GoodBase.Auth,
        magic_link_enabled: false,
        password_enabled: false,
        methods: []
      )

      {:ok, lv, html} = live(conn, ~p"/users/log-in")
      assert has_element?(lv, "#no-login-methods-notice")
      assert html =~ "No login methods are currently available"
    end
  end

  describe "registration visibility and password-only registration flows" do
    test "disabling registration hides nav and home links and blocks /users/register", %{
      conn: conn,
      admin_scope: scope
    } do
      assert :ok = Settings.put("auth:registration_enabled", "false", scope)

      home_html = conn |> get(~p"/") |> html_response(200)
      refute home_html =~ "home-register-link"
      refute home_html =~ "register-link"

      {:ok, login_lv, login_html} = live(conn, ~p"/users/log-in")
      refute has_element?(login_lv, "#register-link")
      refute login_html =~ "Sign up"

      assert {:error, {:redirect, %{to: "/users/log-in", flash: %{"error" => msg}}}} =
               live(conn, ~p"/users/register")

      assert msg =~ "Registration is currently disabled"

      post_conn =
        post(conn, ~p"/users/register", %{
          "user" => %{
            "email" => unique_user_email(),
            "password" => valid_user_password(),
            "password_confirmation" => valid_user_password()
          }
        })

      assert redirected_to(post_conn) == ~p"/users/log-in"

      assert Phoenix.Flash.get(post_conn.assigns.flash, :error) =~
               "Registration is currently disabled"
    end

    test "password-only registration with require_email_confirmation: true confirms via /users/confirm/:token before login",
         %{conn: conn, admin_scope: scope} do
      assert :ok = Settings.put("auth:magic_link_enabled", "false", scope)
      assert Settings.get("auth:require_email_confirmation") == true

      email = unique_user_email()
      password = valid_user_password()

      {:ok, lv, _html} = live(conn, ~p"/users/register")
      assert has_element?(lv, ~s|input[name="user[password]"]|)
      assert has_element?(lv, ~s|input[name="user[password_confirmation]"]|)

      {:ok, _login_lv, login_html} =
        lv
        |> form("#registration_form",
          user: %{email: email, password: password, password_confirmation: password}
        )
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      assert login_html =~ "Check your email to confirm your address before logging in."

      assert_receive {:email, %{to: [{"", ^email}]} = sent}
      assert sent.text_body =~ "/users/confirm/"

      # Unconfirmed user is blocked from logging in and shown a resend confirmation link
      blocked_conn =
        post(conn, ~p"/users/log-in", %{"user" => %{"email" => email, "password" => password}})

      assert redirected_to(blocked_conn) == ~p"/users/log-in"

      assert Phoenix.Flash.get(blocked_conn.assigns.flash, :error) =~
               "must confirm your email address"

      {:ok, login_lv_after, _html} = live(blocked_conn, ~p"/users/log-in")
      assert has_element?(login_lv_after, "#resend-confirmation-link")

      # Resending confirmation via /users/confirm sends a fresh token without enumerating
      {:ok, resend_lv, _html} = live(conn, ~p"/users/confirm")

      {:ok, _lv, resend_html} =
        resend_lv
        |> form("#resend_confirmation_form", user: %{email: email})
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      assert resend_html =~ "If your email is in our system"

      user = Accounts.get_user_by_email(email)
      assert is_nil(user.confirmed_at)

      {:ok, confirm_email} =
        Accounts.deliver_email_confirmation_instructions(
          user,
          &"http://localhost:4000/users/confirm/#{&1}"
        )

      [_, token] = Regex.run(~r|/users/confirm/([^\s"]+)|, confirm_email.text_body)

      # Visiting GET /users/confirm/:token does NOT confirm until submitted
      {:ok, confirm_lv, _html} = live(conn, ~p"/users/confirm/#{token}")
      assert is_nil(Accounts.get_user_by_email(email).confirmed_at)

      {:ok, _lv, confirmed_html} =
        confirm_lv
        |> form("#confirm_email_form")
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      assert confirmed_html =~ "Email confirmed successfully."
      assert Accounts.get_user_by_email(email).confirmed_at

      # Now password login succeeds
      ok_conn =
        post(conn, ~p"/users/log-in", %{"user" => %{"email" => email, "password" => password}})

      assert get_session(ok_conn, :user_token)
    end

    test "password-only registration with require_email_confirmation: false signs in immediately and allows optional confirmation",
         %{conn: conn, admin_scope: scope} do
      assert :ok =
               Settings.put_many(
                 [
                   {"auth:magic_link_enabled", "false"},
                   {"auth:require_email_confirmation", "false"}
                 ],
                 scope
               )

      email = unique_user_email()
      password = valid_user_password()

      {:ok, lv, _html} = live(conn, ~p"/users/register")

      reg_form =
        form(lv, "#registration_form",
          user: %{email: email, password: password, password_confirmation: password}
        )

      render_submit(reg_form)
      signed_in_conn = follow_trigger_action(reg_form, conn)

      assert get_session(signed_in_conn, :user_token)
      assert Phoenix.Flash.get(signed_in_conn.assigns.flash, :info) =~ "Account created"

      user = Accounts.get_user_by_email(email)
      assert user
      assert is_nil(user.confirmed_at)

      # Unconfirmed user can also log in again with password when confirmation is not required
      relogin_conn =
        post(conn, ~p"/users/log-in", %{"user" => %{"email" => email, "password" => password}})

      assert get_session(relogin_conn, :user_token)

      # Clicking optional confirmation link while signed in confirms email and redirects to /dashboard
      {:ok, confirm_email} =
        Accounts.deliver_email_confirmation_instructions(
          user,
          &"http://localhost:4000/users/confirm/#{&1}"
        )

      [_, token] = Regex.run(~r|/users/confirm/([^\s"]+)|, confirm_email.text_body)

      {:ok, confirm_lv, _html} = live(log_in_user(conn, user), ~p"/users/confirm/#{token}")

      assert {:error, {:live_redirect, %{to: "/dashboard"}}} =
               confirm_lv |> form("#confirm_email_form") |> render_submit()

      assert Accounts.get_user_by_email(email).confirmed_at
    end
  end

  describe "forgot and reset password" do
    test "available when both magic link and password are enabled, resets password and invalidates sessions",
         %{conn: conn} do
      user = user_fixture() |> set_password()
      existing_session = Accounts.generate_user_session_token(user)

      {:ok, login_lv, _html} = live(conn, ~p"/users/log-in")
      assert has_element?(login_lv, "#forgot-password-link")

      {:ok, forgot_lv, _html} = live(conn, ~p"/users/reset-password")

      {:ok, _lv, forgot_html} =
        forgot_lv
        |> form("#forgot_password_form", user: %{email: user.email})
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      assert forgot_html =~ "If your email is in our system"

      {:ok, reset_email} =
        Accounts.deliver_user_reset_password_instructions(
          user,
          &"http://localhost:4000/users/reset-password/#{&1}"
        )

      [_, token] = Regex.run(~r|/users/reset-password/([^\s"]+)|, reset_email.text_body)

      {:ok, reset_lv, _html} = live(conn, ~p"/users/reset-password/#{token}")
      new_password = "brand new secure password 123!"

      {:ok, _lv, reset_html} =
        reset_lv
        |> form("#reset_password_form",
          user: %{password: new_password, password_confirmation: new_password}
        )
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      assert reset_html =~ "Password reset successfully."
      assert is_nil(Accounts.get_user_by_session_token(existing_session))
      assert User.valid_password?(Accounts.get_user!(user.id), new_password)
    end
  end

  describe "account invitations in password-only mode" do
    test "emails a working password-setup link to newly invited passwordless users", %{
      conn: conn,
      admin_scope: scope
    } do
      assert :ok = Settings.put("auth:magic_link_enabled", "false", scope)

      owner = user_fixture() |> set_password()
      account = account_fixture()
      account_user_fixture(owner, account, :owner)

      invited_email = unique_user_email()

      {:ok, lv, html} =
        conn
        |> log_in_user(owner)
        |> live(~p"/dashboard/accounts/#{account.slug}/users/new")

      assert html =~ "receive a link to set a password"

      lv
      |> form("#account-user-form", %{email: invited_email})
      |> render_submit()

      assert_receive {:email, %{to: [{"", ^invited_email}]} = sent_email}
      assert [_, token] = Regex.run(~r|/users/reset-password/([^\s"]+)|, sent_email.text_body)

      {:ok, reset_lv, reset_html} = live(conn, ~p"/users/reset-password/#{token}")
      assert reset_html =~ "Set your password"

      chosen_password = "invited user password 123!"

      {:ok, _lv, _html} =
        reset_lv
        |> form("#reset_password_form",
          user: %{password: chosen_password, password_confirmation: chosen_password}
        )
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      invited_user = Accounts.get_user_by_email(invited_email)
      assert invited_user.confirmed_at
      assert User.valid_password?(invited_user, chosen_password)
    end
  end
end
