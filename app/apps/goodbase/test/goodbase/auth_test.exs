defmodule GoodBase.AuthTest do
  # Settings cache and Application env for pluggable methods are global.
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import Swoosh.TestAssertions

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{User, UserToken}
  alias GoodBase.Audit
  alias GoodBase.Auth
  alias GoodBase.Auth.Catalog
  alias GoodBase.Settings
  alias GoodBase.Settings.Cache
  alias GoodBase.Settings.Catalog, as: SettingsCatalog

  defmodule ReadySsoMethod do
    use GoodBase.Auth.LoginMethod

    @impl true
    def key, do: "acme_sso"

    @impl true
    def label, do: "Acme SSO"

    @impl true
    def default_enabled?, do: false

    @impl true
    def login_path, do: "/auth/acme"

    @impl true
    def icon, do: "hero-building-office"

    @impl true
    def supports_sudo?, do: true
  end

  defmodule UnreadyMethod do
    use GoodBase.Auth.LoginMethod

    @impl true
    def key, do: "unready_oauth"

    @impl true
    def label, do: "Unready OAuth"

    @impl true
    def default_enabled?, do: false

    @impl true
    def login_path, do: "/auth/unready"

    @impl true
    def ready?, do: false
  end

  defmodule ComponentMethod do
    use GoodBase.Auth.LoginMethod

    @impl true
    def key, do: "passkey_demo"

    @impl true
    def label, do: "Passkeys"

    @impl true
    def default_enabled?, do: false

    @impl true
    def component, do: {__MODULE__, :render_button}

    @impl true
    def supports_sudo?, do: false

    def render_button(_assigns), do: :ok
  end

  defmodule ReservedKeyMethod do
    use GoodBase.Auth.LoginMethod

    @impl true
    def key, do: "password"

    @impl true
    def label, do: "Password"

    @impl true
    def login_path, do: "/auth/password"
  end

  defmodule MissingRenderMethod do
    use GoodBase.Auth.LoginMethod

    @impl true
    def key, do: "broken_method"

    @impl true
    def label, do: "Broken"
  end

  setup do
    prev_auth = Application.get_env(:goodbase, GoodBase.Auth)
    prev_extra = Application.get_env(:goodbase, :extra_auth_methods)
    prev_audit = Application.get_env(:goodbase, Audit)

    on_exit(fn ->
      Enum.each(SettingsCatalog.grouped(), fn {_source, settings} ->
        Enum.each(settings, &Cache.delete(&1.key))
      end)

      restore_env(:goodbase, GoodBase.Auth, prev_auth)
      restore_env(:goodbase, :extra_auth_methods, prev_extra)
      restore_env(:goodbase, Audit, prev_audit)

      Enum.each(SettingsCatalog.grouped(), fn {_source, settings} ->
        Enum.each(settings, &Cache.delete(&1.key))
      end)
    end)

    user = user_fixture() |> set_password()
    %{scope: user_scope_fixture(user), user: user}
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, val), do: Application.put_env(app, key, val)

  describe "default policy readers" do
    test "defaults enable magic link, password, registration, and email confirmation" do
      assert Auth.magic_link_enabled?()
      assert Auth.password_enabled?()
      assert Auth.registration_enabled?()
      assert Auth.require_email_confirmation?()
      assert Auth.self_registration_available?()
      assert Auth.any_login_method_enabled?()
    end

    test "self_registration_available?/0 is false when registration is disabled", %{scope: scope} do
      assert :ok = Settings.put("auth:registration_enabled", "false", scope)
      refute Auth.registration_enabled?()
      refute Auth.self_registration_available?()
    end

    test "self_registration_available?/0 is false when both built-in login methods are disabled",
         %{
           scope: scope
         } do
      Application.put_env(:goodbase, GoodBase.Auth, methods: [ReadySsoMethod])

      assert :ok =
               Settings.put_many(
                 [
                   {"auth:magic_link_enabled", "false"},
                   {"auth:password_enabled", "false"},
                   {"auth:method_acme_sso_enabled", "true"}
                 ],
                 scope
               )

      assert Auth.registration_enabled?()
      refute Auth.self_registration_available?()
      assert Auth.any_login_method_enabled?()
    end
  end

  describe "GoodBase.Auth.Catalog" do
    test "validates link and component methods and merges extra_auth_methods" do
      Application.put_env(:goodbase, :extra_auth_methods, demo: [ReadySsoMethod])
      Application.put_env(:goodbase, GoodBase.Auth, methods: [ComponentMethod])

      assert :ok = Catalog.validate!()
      assert Catalog.methods() == [ReadySsoMethod, ComponentMethod]
      assert Catalog.setting_key(ReadySsoMethod) == "auth:method_acme_sso_enabled"
    end

    test "extra_auth_methods entries can be disabled with false" do
      Application.put_env(:goodbase, :extra_auth_methods, demo: [ReadySsoMethod], disabled: false)
      Application.put_env(:goodbase, GoodBase.Auth, methods: [])

      assert Catalog.methods() == [ReadySsoMethod]

      Application.put_env(:goodbase, :extra_auth_methods, demo: false)
      assert Catalog.methods() == []
    end

    test "rejects reserved keys" do
      Application.put_env(:goodbase, GoodBase.Auth, methods: [ReservedKeyMethod])

      assert_raise ArgumentError, ~r/reserved/, fn ->
        Catalog.validate!()
      end
    end

    test "rejects methods missing both login_path and component" do
      Application.put_env(:goodbase, GoodBase.Auth, methods: [MissingRenderMethod])

      assert_raise ArgumentError, ~r/login_path\/0 or component\/0/, fn ->
        Catalog.validate!()
      end
    end

    test "rejects duplicate keys" do
      Application.put_env(:goodbase, GoodBase.Auth, methods: [ReadySsoMethod, ReadySsoMethod])

      assert_raise ArgumentError, ~r/duplicate/, fn ->
        Catalog.validate!()
      end
    end
  end

  describe "enabled_methods/1" do
    test "filters by enabled setting, ready?/0, and sudo option", %{scope: scope} do
      Application.put_env(:goodbase, GoodBase.Auth,
        methods: [ReadySsoMethod, UnreadyMethod, ComponentMethod]
      )

      assert Auth.enabled_methods() == []

      assert :ok = Settings.put("auth:method_acme_sso_enabled", "true", scope)
      assert :ok = Settings.put("auth:method_unready_oauth_enabled", "true", scope)
      assert :ok = Settings.put("auth:method_passkey_demo_enabled", "true", scope)

      assert Auth.enabled_methods() == [ReadySsoMethod, ComponentMethod]
      assert Auth.enabled_methods(sudo: true) == [ReadySsoMethod]
    end
  end

  describe "password registration, email confirmation, and password reset" do
    test "register_user_with_password/1 creates an unconfirmed user with hashed password" do
      email = unique_user_email()
      password = valid_user_password()

      assert {:ok, %User{} = user} =
               Accounts.register_user_with_password(%{
                 "email" => email,
                 "password" => password,
                 "password_confirmation" => password
               })

      assert user.email == email
      assert is_nil(user.confirmed_at)
      assert User.valid_password?(user, password)
    end

    test "confirm_user_by_token/1 confirms user, deletes confirm tokens, and preserves sessions" do
      email = unique_user_email()
      password = valid_user_password()

      {:ok, user} =
        Accounts.register_user_with_password(%{
          "email" => email,
          "password" => password,
          "password_confirmation" => password
        })

      session_token = Accounts.generate_user_session_token(user)

      {:ok, email_msg} =
        Accounts.deliver_email_confirmation_instructions(user, &"https://app.test/confirm/#{&1}")

      assert_email_sent(email_msg)
      [_, token] = Regex.run(~r|https://app\.test/confirm/([^\s"]+)|, email_msg.text_body)

      assert Accounts.get_user_by_email_confirmation_token(token).id == user.id
      assert {:ok, confirmed} = Accounts.confirm_user_by_token(token)
      assert confirmed.confirmed_at

      # Token is one-time use and sessions remain valid
      assert is_nil(Accounts.get_user_by_email_confirmation_token(token))
      assert {:error, :not_found} = Accounts.confirm_user_by_token(token)
      assert {session_user, _} = Accounts.get_user_by_session_token(session_token)
      assert session_user.id == user.id
    end

    test "reset_user_password/2 updates password, confirms unconfirmed user, revokes sessions, and audits" do
      Application.put_env(:goodbase, Audit,
        api_key: "test_key",
        base_url: "https://audit.example.test"
      )

      email = unique_user_email()
      old_password = valid_user_password()

      {:ok, user} =
        Accounts.register_user_with_password(%{
          "email" => email,
          "password" => old_password,
          "password_confirmation" => old_password
        })

      session_token = Accounts.generate_user_session_token(user)

      {:ok, email_msg} =
        Accounts.deliver_user_reset_password_instructions(user, &"https://app.test/reset/#{&1}")

      [_, token] = Regex.run(~r|https://app\.test/reset/([^\s"]+)|, email_msg.text_body)

      assert Accounts.get_user_by_reset_password_token(token).id == user.id

      new_password = "new valid password 123!"

      assert {:ok, {updated_user, expired_tokens}} =
               Accounts.reset_user_password(user, %{
                 "password" => new_password,
                 "password_confirmation" => new_password
               })

      assert updated_user.confirmed_at
      assert User.valid_password?(updated_user, new_password)
      assert Enum.any?(expired_tokens, &(&1.context == "session"))
      assert is_nil(Accounts.get_user_by_session_token(session_token))
      assert is_nil(Accounts.get_user_by_reset_password_token(token))

      entries =
        Repo.all(
          from r in "runs",
            prefix: "pgflow",
            where: r.flow_slug == "audit_deliver",
            select: r.input
        )
        |> Enum.map(& &1["entry"])

      assert Enum.any?(entries, fn entry ->
               entry["action"] == "user.password_reset" and entry["resource_id"] == user.id
             end)
    end

    test "deliver_account_user_added_notification/4 includes 7-day set_password link in password-only mode",
         %{scope: scope} do
      assert :ok = Settings.put("auth:magic_link_enabled", "false", scope)

      account = account_fixture()
      invited = unconfirmed_user_fixture()
      membership = account_user_fixture(invited, account, :member) |> Repo.preload(:user)

      {:ok, email_msg} =
        Accounts.deliver_account_user_added_notification(
          membership,
          account,
          "https://app.test/dashboard/accounts/#{account.slug}",
          set_password_url: &"https://app.test/users/reset-password/#{&1}"
        )

      assert email_msg.text_body =~ "set your password"
      assert [_, token] = Regex.run(~r|users/reset-password/([^\s"]+)|, email_msg.text_body)
      assert Accounts.get_user_by_reset_password_token(token).id == invited.id

      # Verify 7-day expiry works even past the 60-minute reset_password window
      {1, nil} =
        from(t in UserToken, where: t.user_id == ^invited.id and t.context == "set_password")
        |> Repo.update_all(
          set: [inserted_at: NaiveDateTime.add(NaiveDateTime.utc_now(:second), -3, :day)]
        )

      assert Accounts.get_user_by_reset_password_token(token).id == invited.id
    end
  end
end
