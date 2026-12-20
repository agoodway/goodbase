defmodule GoodBase.Notifications.ChannelsTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  alias GoodBase.Notifications
  alias GoodBase.Notifications.{Catalog, DeliverJob, Kind, Notification}
  alias GoodBase.Notifications.Channels.SMS
  alias GoodBase.Templates.Template

  defmodule Alerts do
    def key, do: "alerts"
    def name, do: "Alerts"

    def kinds,
      do: [
        %Kind{
          name: "alerts:member",
          label: "Member",
          description: "Member",
          defaults: %{email: :off, in_app: :off, push: :immediate}
        },
        %Kind{
          name: "alerts:ping",
          label: "Ping",
          description: "Ping",
          scope: :system,
          defaults: %{email: :off, in_app: :off, push: :immediate}
        }
      ]

    def render(_, _), do: %{title: "Ping", body: nil, path: nil}
  end

  defmodule Push do
    def key, do: :push
    def label, do: "Push"
    def allowed_deliveries, do: [:off, :immediate]

    def deliver(n, user, rendered, _opts) do
      if Process.delete(:fail_push) do
        {:error, :retry}
      else
        send(self(), {user.id, n.id, rendered.title})
        :ok
      end
    end
  end

  setup do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_notification_channels, alerts: Push)
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_notification_sources, alerts: Alerts)
    assert :ok = Catalog.validate!()
    :ok
  end

  defmodule Messages do
    def key, do: "alerts"
    def name, do: "Alerts"

    def templates,
      do: [
        %Template{
          key: "alerts:sms",
          kind: "sms",
          label: "Alert",
          description: "Alert",
          defaults: %{body: "Alert {{ notification.title }}"},
          sample: %{"notification" => %{"title" => "Ping"}}
        }
      ]

    def send_once(user, body, id) do
      send(self(), {:sms, user.id, body, id})
      :ok
    end

    def deliver(user, body) do
      send(self(), {:sms, user.id, body})
      :ok
    end
  end

  test "SMS validates the selected template and delivers its rendered body" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_template_sources, alerts: Messages)

    GoodBase.TestEnv.put_env_on_exit(:goodbase, SMS,
      template: "alerts:sms",
      sender: {Messages, :deliver}
    )

    assert :ok = SMS.validate!()
    assert :ok = SMS.deliver(%Notification{}, user_fixture(), %{title: "Ping"}, [])
    assert_received {:sms, _, "Alert Ping"}
  end

  test "retry after another channel fails skips a successful SMS" do
    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_template_sources, alerts: Messages)

    GoodBase.TestEnv.put_env_on_exit(:goodbase, SMS,
      template: "alerts:sms",
      sender: {Messages, :send_once}
    )

    GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_notification_channels,
      sms: SMS,
      alerts: Push
    )

    user = user_fixture()
    assert {:ok, 1} = Notifications.notify(nil, "alerts:ping", [user.id])
    n = Repo.get_by!(Notification, kind: "alerts:ping")

    Repo.update!(
      Ecto.Changeset.change(n, channels: %{"sms" => "immediate", "push" => "immediate"})
    )

    Process.put(:fail_push, true)
    assert_raise RuntimeError, fn -> DeliverJob.run(%{"ids" => [n.id]}) end
    assert_received {:sms, _, "Alert Ping", id}
    assert id == n.id
    DeliverJob.run(%{"ids" => [id]})
    refute_received {:sms, _, _, _}
    assert_received {_, ^id, "Ping"}
  end

  test "custom preferences round trip without affecting built-in channels" do
    %{user: user, account: account} = member_with_template_role("member")
    scope = account_scope_fixture(user, account)
    name = "alerts:member"

    assert {:ok, prefs} =
             Notifications.update_preferences(scope, [
               %{kind: name, channel: "push", delivery: "off"}
             ])

    assert Enum.find(prefs, &(&1.kind.name == name)).push == %{delivery: :off, source: :override}
    assert {:ok, 0} = Notifications.notify(account.id, name, [user.id])
    assert {:ok, _} = Notifications.reset_kind(scope, name)
    assert {:ok, 1} = Notifications.notify(account.id, name, [user.id])
  end

  test "custom-only system notification delivers via configured adapter" do
    user = user_fixture()
    assert {:ok, 1} = Notifications.notify(nil, "alerts:ping", [user.id])
    n = Repo.get_by!(Notification, kind: "alerts:ping")
    DeliverJob.run(%{"ids" => [n.id]})
    assert_received {_, _, "Ping"}
  end
end
