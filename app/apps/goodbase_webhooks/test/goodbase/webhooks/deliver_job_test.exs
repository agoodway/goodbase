defmodule GoodBase.Webhooks.DeliverJobTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.WebhooksFixtures

  alias GoodBase.Notifications.Notification
  alias GoodBase.Webhooks
  alias GoodBase.Webhooks.{Attempt, DeliverJob, Delivery, Endpoint, Receiver, Signature}

  setup do
    original = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks)
    on_exit(fn -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks, original) end)
    %{account: account_fixture()}
  end

  defp put_config(changes) do
    config = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks, [])
    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks, Keyword.merge(config, changes))
  end

  defp reply(status, body \\ "", headers \\ []) do
    fn conn ->
      conn
      |> Plug.Conn.merge_resp_headers(headers)
      |> Plug.Conn.send_resp(status, body)
    end
  end

  # Emits example:ping to one endpoint at the receiver and returns the delivery.
  defp emit_to(account, url, attrs \\ []) do
    endpoint = endpoint_fixture(account, Keyword.merge([url: url], attrs))
    {:ok, event} = Webhooks.emit(account.id, "example:ping", %{"n" => 1})
    Repo.get_by!(Delivery, event_id: event.id, endpoint_id: endpoint.id)
  end

  defp reload(delivery), do: Repo.get!(Delivery, delivery.id)
  defp attempts(delivery), do: Repo.all(from a in Attempt, where: a.delivery_id == ^delivery.id)

  defp seconds_ahead(%DateTime{} = at), do: DateTime.diff(at, DateTime.utc_now())

  # The emit's own run also names the delivery, so tests compare counts.
  defp runs_for(delivery_id) do
    query =
      from r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "webhook_deliver",
        where: fragment("? = ?", r.input, ^%{"ids" => [delivery_id]})

    Repo.aggregate(query, :count)
  end

  test "2xx: succeeded, and the request is signed over the bytes received", %{account: account} do
    %{url: url} = Receiver.start(reply(204))
    delivery = emit_to(account, url)
    endpoint = Repo.get!(Endpoint, delivery.endpoint_id)

    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"succeeded" => 1}

    assert_received {:webhook, %{headers: headers, body: body, host: host}}
    assert host == "localhost"
    assert headers["webhook-id"] == delivery.event_id
    assert headers["content-type"] == "application/json"
    assert Jason.decode!(body)["id"] == delivery.event_id

    assert Signature.verify(
             headers["webhook-signature"],
             endpoint.secret,
             headers["webhook-id"],
             String.to_integer(headers["webhook-timestamp"]),
             body
           )

    delivery = reload(delivery)
    assert delivery.status == :succeeded
    assert delivery.delivered_at
    assert delivery.attempt_count == 1
    assert delivery.last_status_code == 204
    assert delivery.lease_until == nil
    assert [%Attempt{status_code: 204, manual: false, error: nil}] = attempts(delivery)
  end

  test "500: retried in about 5 s, and the endpoint starts failing", %{account: account} do
    %{url: url} = Receiver.start(reply(500, "boom"))
    delivery = emit_to(account, url)

    before = runs_for(delivery.id)
    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"retrying" => 1}

    delivery = reload(delivery)
    assert delivery.status == :pending
    assert delivery.attempt_count == 1
    assert seconds_ahead(delivery.next_attempt_at) in 3..6
    assert runs_for(delivery.id) == before + 1
    assert [%Attempt{status_code: 500, response_body: "boom"}] = attempts(delivery)
    assert Repo.get!(Endpoint, delivery.endpoint_id).failing_since

    # Not due yet: a second run leaves it alone.
    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"skipped" => 1}
  end

  test "Retry-After stretches the wait", %{account: account} do
    %{url: url} = Receiver.start(reply(503, "", [{"retry-after", "3600"}]))
    delivery = emit_to(account, url)

    DeliverJob.run(%{"ids" => [delivery.id]})
    assert seconds_ahead(reload(delivery).next_attempt_at) in 3595..3600
  end

  test "410: failed, endpoint disabled as gone, managers notified", %{account: account} do
    manager = member_with_permissions(account, ["webhooks:view", "webhooks:manage"])
    viewer = member_with_permissions(account, ["webhooks:view"])
    %{url: url} = Receiver.start(reply(410))
    delivery = emit_to(account, url)

    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"gone" => 1}

    assert reload(delivery).status == :failed
    endpoint = Repo.get!(Endpoint, delivery.endpoint_id)
    refute endpoint.enabled
    assert endpoint.disabled_reason == :gone

    recipients =
      Repo.all(
        from n in Notification, where: n.kind == "webhooks:endpoint_disabled", select: n.user_id
      )

    assert manager.id in recipients
    refute viewer.id in recipients
  end

  test "a redirect is recorded, not followed", %{account: account} do
    %{url: url} = Receiver.start(reply(302, "", [{"location", "http://localhost:1/elsewhere"}]))
    delivery = emit_to(account, url)

    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"retrying" => 1}
    assert_received {:webhook, _}
    refute_received {:webhook, _}
    assert [%Attempt{status_code: 302}] = attempts(delivery)
  end

  test "a receiver that never answers times out", %{account: account} do
    put_config(receive_timeout: 200)

    %{url: url} =
      Receiver.start(fn conn ->
        Process.sleep(1_000)
        Plug.Conn.send_resp(conn, 200, "")
      end)

    delivery = emit_to(account, url)

    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"retrying" => 1}
    assert [%Attempt{status_code: nil, error: error}] = attempts(delivery)
    assert error =~ "timeout"
  end

  test "the eighth failure fails the delivery and schedules nothing", %{account: account} do
    %{url: url} = Receiver.start(reply(500))
    delivery = emit_to(account, url)

    Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id), set: [attempt_count: 7])
    before = runs_for(delivery.id)

    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"failed" => 1}
    delivery = reload(delivery)
    assert delivery.status == :failed
    assert delivery.attempt_count == 8
    assert runs_for(delivery.id) == before
  end

  test "one failing endpoint does not touch another's delivery", %{account: account} do
    %{url: bad} = Receiver.start(reply(500))
    %{url: good} = Receiver.start(reply(200))
    bad_endpoint = endpoint_fixture(account, url: bad)
    good_endpoint = endpoint_fixture(account, url: good)
    {:ok, event} = Webhooks.emit(account.id, "example:ping", %{})

    ids = Repo.all(from d in Delivery, where: d.event_id == ^event.id, select: d.id)
    assert DeliverJob.run(%{"ids" => ids}) == %{"retrying" => 1, "succeeded" => 1}

    bad_delivery = Repo.get_by!(Delivery, endpoint_id: bad_endpoint.id)
    good_delivery = Repo.get_by!(Delivery, endpoint_id: good_endpoint.id)
    assert bad_delivery.status == :pending and seconds_ahead(bad_delivery.next_attempt_at) > 0
    assert good_delivery.status == :succeeded and good_delivery.next_attempt_at == nil
  end

  test "a disabled endpoint gets no request", %{account: account} do
    %{url: url} = Receiver.start(reply(200))
    delivery = emit_to(account, url)
    Webhooks.put_disabled(Repo.get!(Endpoint, delivery.endpoint_id), :manual)

    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"endpoint_disabled" => 1}
    refute_received {:webhook, _}
    assert reload(delivery).status == :pending
    assert reload(delivery).lease_until == nil
  end

  test "a live lease is skipped and an expired one is taken", %{account: account} do
    %{url: url} = Receiver.start(reply(200))
    delivery = emit_to(account, url)

    lease = fn at ->
      Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id), set: [lease_until: at])
    end

    lease.(DateTime.add(DateTime.utc_now(), 30))
    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"skipped" => 1}
    refute_received {:webhook, _}

    lease.(DateTime.add(DateTime.utc_now(), -1))
    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"succeeded" => 1}
    assert_received {:webhook, _}
  end

  test "five days of failures disable the endpoint", %{account: account} do
    %{url: url} = Receiver.start(reply(500))
    since = DateTime.add(DateTime.utc_now(), -6 * 24 * 3600)
    delivery = emit_to(account, url, failing_since: since)

    DeliverJob.run(%{"ids" => [delivery.id]})
    endpoint = Repo.get!(Endpoint, delivery.endpoint_id)
    refute endpoint.enabled
    assert endpoint.disabled_reason == :failing
  end

  test "a manual attempt neither counts nor schedules", %{account: account} do
    %{url: url} = Receiver.start(reply(500))
    delivery = emit_to(account, url)

    Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id),
      set: [status: :failed, attempt_count: 8, next_attempt_at: nil]
    )

    before = runs_for(delivery.id)

    assert DeliverJob.run(%{"ids" => [delivery.id], "manual" => true}) == %{"failed" => 1}
    delivery = reload(delivery)
    assert delivery.status == :failed
    assert delivery.attempt_count == 8
    assert runs_for(delivery.id) == before
    assert [%Attempt{manual: true}] = attempts(delivery)
  end

  test "an address refused at send time is never connected to", %{account: account} do
    # Saved while allowed; at send time localhost is no longer allowed, as a
    # DNS answer that changed to a private address would be.
    %{port: port} = Receiver.start(reply(200))
    delivery = emit_to(account, "https://localhost:#{port}/hook")
    put_config(allow_hosts: [])

    assert DeliverJob.run(%{"ids" => [delivery.id]}) == %{"retrying" => 1}
    refute_received {:webhook, _}
    assert [%Attempt{error: "address_not_allowed", status_code: nil}] = attempts(delivery)
  end

  test "stores at most 4 KB of the response body", %{account: account} do
    %{url: url} = Receiver.start(reply(500, String.duplicate("x", 10_000)))
    delivery = emit_to(account, url)

    DeliverJob.run(%{"ids" => [delivery.id]})
    assert [%Attempt{response_body: body}] = attempts(delivery)
    assert byte_size(body) == 4096
  end
end
