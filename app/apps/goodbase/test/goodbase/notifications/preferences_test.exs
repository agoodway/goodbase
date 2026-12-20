defmodule GoodBase.Notifications.PreferencesTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Notifications
  alias GoodBase.Notifications.Catalog

  setup do
    %{user: user, account: account} = member_with_template_role("member")
    %{scope: account_scope_fixture(user, account), user: user, account: account}
  end

  defp pref(prefs, name), do: Enum.find(prefs, &(&1.kind.name == name))

  test "a member with no overrides gets every default", %{scope: scope} do
    prefs = Notifications.preferences(scope)
    ping = pref(prefs, "fixture:ping")

    assert ping.in_app == %{delivery: :immediate, source: :default}
    assert ping.email == %{delivery: :immediate, source: :default}
    assert pref(prefs, "members:roles_changed").email == %{delivery: :digest, source: :default}
  end

  test "an override shows as override and leaves other kinds alone", %{scope: scope} do
    assert {:ok, prefs} =
             Notifications.update_preferences(scope, [
               %{kind: "fixture:ping", channel: "email", delivery: "off"}
             ])

    assert pref(prefs, "fixture:ping").email == %{delivery: :off, source: :override}
    assert pref(prefs, "fixture:ping").in_app.source == :default
    assert pref(prefs, "members:added").email.source == :default
    assert pref(Notifications.preferences(scope), "fixture:ping").email.delivery == :off
  end

  test "a batch with one bad entry changes nothing", %{scope: scope} do
    assert {:error, {:invalid, [%{index: 1, field: :delivery}]}} =
             Notifications.update_preferences(scope, [
               %{kind: "fixture:ping", channel: :email, delivery: :off},
               %{kind: "fixture:ping", channel: :in_app, delivery: :digest}
             ])

    assert pref(Notifications.preferences(scope), "fixture:ping").email.source == :default
  end

  test "an unknown kind or channel is invalid, not a raise", %{scope: scope} do
    assert {:error, {:invalid, [%{index: 0, field: :kind}, %{index: 1, field: :channel}]}} =
             Notifications.update_preferences(scope, [
               %{kind: "fixture:pong", channel: :email, delivery: :off},
               %{kind: "fixture:ping", channel: "sms", delivery: :off}
             ])
  end

  test "a nil delivery and reset_kind restore the default", %{scope: scope} do
    {:ok, _} =
      Notifications.update_preferences(scope, [
        %{kind: "fixture:ping", channel: :email, delivery: :off},
        %{kind: "fixture:ping", channel: :in_app, delivery: :off}
      ])

    {:ok, prefs} =
      Notifications.update_preferences(scope, [
        %{kind: "fixture:ping", channel: :email, delivery: nil}
      ])

    assert pref(prefs, "fixture:ping").email.source == :default
    assert pref(prefs, "fixture:ping").in_app.source == :override

    {:ok, prefs} = Notifications.reset_kind(scope, "fixture:ping")
    assert pref(prefs, "fixture:ping").in_app == %{delivery: :immediate, source: :default}
  end

  test "a kind the user may not receive is not allowed but can be overridden", %{scope: scope} do
    restricted = pref(Notifications.preferences(scope), "fixture:restricted_ping")
    refute restricted.allowed
    assert pref(Notifications.preferences(scope), "fixture:ping").allowed

    {:ok, prefs} =
      Notifications.update_preferences(scope, [
        %{kind: "fixture:restricted_ping", channel: :email, delivery: :off}
      ])

    assert pref(prefs, "fixture:restricted_ping") |> Map.take([:allowed, :email]) ==
             %{allowed: false, email: %{delivery: :off, source: :override}}
  end

  test "an owner may receive every kind" do
    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :owner)

    assert account_scope_fixture(user, account)
           |> Notifications.preferences()
           |> Enum.all?(& &1.allowed)
  end

  test "a former member is unauthorized", %{scope: scope, user: user, account: account} do
    Repo.delete_all(
      from(au in GoodBase.Accounts.AccountUser,
        where: au.user_id == ^user.id and au.account_id == ^account.id
      )
    )

    assert {:error, :unauthorized} =
             Notifications.update_preferences(scope, [
               %{kind: "fixture:ping", channel: :email, delivery: :off}
             ])
  end

  test "a stored preference of a kind that left the catalog is ignored", ctx do
    now = DateTime.utc_now()

    Repo.insert_all("notification_preferences", [
      %{
        id: Ecto.UUID.bingenerate(),
        account_id: Ecto.UUID.dump!(ctx.account.id),
        user_id: Ecto.UUID.dump!(ctx.user.id),
        kind: "gone:kind",
        channel: "email",
        delivery: "off",
        inserted_at: now,
        updated_at: now
      }
    ])

    refute Enum.any?(Notifications.preferences(ctx.scope), &(&1.kind.name == "gone:kind"))
  end

  test "effective_deliveries/3 resolves many users in one call", %{scope: scope, user: user} do
    other = user_fixture()

    {:ok, _} =
      Notifications.update_preferences(scope, [
        %{kind: "fixture:ping", channel: :email, delivery: :off}
      ])

    kind = Catalog.fetch!("fixture:ping")

    assert Notifications.effective_deliveries(scope.account.id, [user.id, other.id], kind) == %{
             user.id => %{in_app: :immediate, email: :off},
             other.id => %{in_app: :immediate, email: :immediate}
           }
  end
end
