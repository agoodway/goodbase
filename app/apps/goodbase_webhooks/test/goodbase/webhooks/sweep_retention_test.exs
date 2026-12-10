defmodule GoodBase.Webhooks.SweepRetentionTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.WebhooksFixtures

  alias GoodBase.Notifications.Notification
  alias GoodBase.Webhooks
  alias GoodBase.Webhooks.{Attempt, Delivery, Event, NotificationSource, Retention, Sweep}

  setup do
    account = account_fixture()
    %{account: account, endpoint: endpoint_fixture(account)}
  end

  defp delivery(account, endpoint, changes) do
    {:ok, event} = Webhooks.emit(account.id, "example:ping", %{})
    d = Repo.get_by!(Delivery, event_id: event.id, endpoint_id: endpoint.id)
    if changes != [], do: Repo.update_all(from(x in Delivery, where: x.id == ^d.id), set: changes)
    d.id
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds)

  test "re-enqueues only overdue, unleased deliveries of enabled endpoints", %{
    account: account,
    endpoint: endpoint
  } do
    overdue = delivery(account, endpoint, next_attempt_at: ago(120))
    recent = delivery(account, endpoint, next_attempt_at: ago(30))
    leased = delivery(account, endpoint, next_attempt_at: ago(120), lease_until: ago(-30))
    done = delivery(account, endpoint, next_attempt_at: ago(120), status: :succeeded)

    disabled = endpoint_fixture(account)
    off = delivery(account, disabled, next_attempt_at: ago(120))
    Webhooks.put_disabled(disabled, :manual)

    before = Repo.aggregate(from(r in "runs", prefix: "pgflow"), :count)
    assert Sweep.run() == %{"enqueued" => 1}
    assert Repo.aggregate(from(r in "runs", prefix: "pgflow"), :count) == before + 1

    [%{"ids" => ids}] =
      Repo.all(
        from r in "runs",
          prefix: "pgflow",
          where: r.flow_slug == "webhook_deliver",
          order_by: [desc: r.started_at],
          limit: 1,
          select: r.input
      )

    assert ids == [overdue]
    for id <- [recent, leased, done, off], do: refute(id in ids)
  end

  test "retention deletes events past 30 days with their deliveries and attempts", %{
    account: account,
    endpoint: endpoint
  } do
    old = delivery(account, endpoint, [])
    young = delivery(account, endpoint, [])

    for {id, days} <- [{old, 31}, {young, 29}] do
      d = Repo.get!(Delivery, id)
      Repo.insert!(%Attempt{delivery_id: id, attempted_at: ago(0), duration_ms: 1})

      Repo.update_all(from(e in Event, where: e.id == ^d.event_id),
        set: [inserted_at: ago(days * 86_400)]
      )
    end

    assert Retention.run() == %{"deleted" => 1}
    refute Repo.get(Delivery, old)
    assert Repo.get(Delivery, young)
    assert Repo.aggregate(Attempt, :count) == 1
  end

  describe "notification source" do
    defp disabled_notification(account, endpoint) do
      manager = member_with_permissions(account, ["webhooks:view", "webhooks:manage"])
      Webhooks.put_disabled(endpoint, :gone)

      notification =
        Repo.get_by!(Notification, user_id: manager.id, kind: "webhooks:endpoint_disabled")

      {manager, notification}
    end

    test "links to the endpoint for a reader who can view it", %{
      account: account,
      endpoint: endpoint
    } do
      {manager, notification} = disabled_notification(account, endpoint)
      scope = account_scope_fixture(manager, account)

      assert %{title: title, body: body, path: path} =
               NotificationSource.render(notification, scope)

      assert title =~ endpoint.url
      assert body =~ "410"
      assert path == "/dashboard/accounts/#{account.slug}/webhooks/#{endpoint.id}"
    end

    test "no link once the endpoint is gone, and old params do not raise", %{
      account: account,
      endpoint: endpoint
    } do
      {manager, notification} = disabled_notification(account, endpoint)
      scope = account_scope_fixture(manager, account)
      Repo.delete!(endpoint)

      assert %{path: nil} = NotificationSource.render(notification, scope)

      assert %{path: nil, body: nil} =
               NotificationSource.render(%{notification | params: %{}}, scope)
    end

    test "a reader without webhooks:view gets no link", %{account: account, endpoint: endpoint} do
      {_manager, notification} = disabled_notification(account, endpoint)
      viewer = member_with_permissions(account, ["webhooks:manage"])

      assert %{path: nil} =
               NotificationSource.render(notification, account_scope_fixture(viewer, account))
    end
  end

  test "start_workers/2 logs a failure and keeps going" do
    test = self()

    start = fn
      :bad ->
        {:error, :nope}

      mod ->
        send(test, {:started, mod})
        {:ok, self()}
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert GoodBase.Webhooks.Supervisor.start_workers([:bad, :good], start) == :ok
      end)

    assert log =~ ":bad"
    assert_received {:started, :good}
  end
end
