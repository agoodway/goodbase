defmodule GoodBase.Webhooks.HookAdoptionTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.TestEnv
  alias GoodBase.{CatalogContributions, Notifications, Repo, Webhooks}
  alias GoodBase.Webhooks.Inbound.Event

  defmodule Neighbor do
    def key, do: "neighbor"
    def name, do: "Neighbor"
    def kinds, do: []
  end

  test "the optional named notification source composes and rejects a hook duplicate" do
    config = Application.get_env(:goodbase, Notifications, [])
    sources = Keyword.fetch!(config, :sources) -- [Webhooks.NotificationSource]
    put_env_on_exit(:goodbase, Notifications, Keyword.put(config, :sources, sources))
    key = :extra_notification_sources
    put_env_on_exit(:goodbase, key, Application.get_env(:goodbase, key, []))
    merge_keyword_env(:goodbase, key, webhooks: Webhooks.NotificationSource, downstream: Neighbor)
    assert Enum.count(Notifications.Catalog.sources(), &(&1 == Webhooks.NotificationSource)) == 1
    snapshot = %{"notifications.sources" => %{entries: [Webhooks.NotificationSource]}}

    CatalogContributions.with_snapshot(snapshot, fn ->
      assert_raise ArgumentError,
                   ~r/Webhooks.NotificationSource overlaps legacy slot/,
                   &Notifications.Catalog.validate!/0
    end)

    merge_keyword_env(:goodbase, key, webhooks: false)
    refute Webhooks.NotificationSource in Notifications.Catalog.sources()
    assert Neighbor in Notifications.Catalog.sources()
  end

  test "invalid signatures leave no write or secret in the rejection diagnostics", %{conn: conn} do
    put_env_on_exit(:goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug)
    ep = GoodBase.InboundWebhooksFixtures.inbound_endpoint_fixture()
    event = [:goodbase_webhooks, :inbound, :rejected]
    ref = make_ref()
    :ok = :telemetry.attach(ref, event, &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)

    response =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("webhook-id", "one")
      |> put_req_header("webhook-timestamp", Integer.to_string(System.os_time(:second)))
      |> put_req_header("webhook-signature", "v1,bad-canary")
      |> post("/webhooks/in/#{ep.token}", ~s({"private":"body-canary"}))

    assert json_response(response, 401) == %{"error" => "unauthorized"}
    assert_received {:rejected, measurements, meta}
    assert measurements == %{count: 1}

    assert meta == %{
             reason: :invalid_signature,
             status: 401,
             endpoint_id: ep.id,
             account_id: nil,
             handler: ep.handler
           }

    refute_received {:rejected, _, _}

    assert Repo.aggregate(Event, :count) == 0
    assert is_nil(Repo.reload!(ep).last_received_at)
  end

  def observe(_, measurements, meta, pid), do: send(pid, {:rejected, measurements, meta})
end
