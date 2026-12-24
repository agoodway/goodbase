defmodule GoodBase.Payments.SetupTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.TestEnv, only: [put_env_on_exit: 3]

  alias GoodBase.Accounts.Scope
  alias GoodBase.Payments.Setup, as: PaymentsSetup
  alias GoodBase.Payments.Stripe.WebhookHandler
  alias GoodBase.Setup
  alias GoodBase.Setup.Step
  alias GoodBase.Webhooks.Inbound

  @old_secret "whsec_" <> Base.encode64("old-secret")
  @stripe_secret "whsec_" <> Base.encode64("secret-from-stripe")

  setup do
    put_env_on_exit(:goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug)
    scope = Scope.for_user(superadmin_fixture())

    {:ok, endpoint} =
      Inbound.create_endpoint(scope, %{
        "name" => "Stripe",
        "handler" => "stripe",
        "secret" => @old_secret
      })

    %{scope: scope, endpoint: endpoint, url: Inbound.endpoint_url(endpoint)}
  end

  # Serves list, create, update, enable, and ping from an Agent of destinations
  # and reports every request as {:stripe, method, path, body, conn}.
  defp stub_stripe(destinations) do
    {:ok, agent} = Agent.start_link(fn -> destinations end)
    test = self()

    Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: %{}, else: Jason.decode!(raw)
      send(test, {:stripe, conn.method, conn.request_path, body, conn})

      respond(conn, agent, body)
    end)
  end

  # Like Stripe, the list hides webhook_endpoint.url unless the request asks
  # for it with include[0] (Stripe rejects include[]).
  defp respond(%{method: "GET", request_path: "/v2/core/event_destinations"} = conn, agent, _) do
    conn = Plug.Conn.fetch_query_params(conn)
    url? = conn.query_params["include"] == %{"0" => "webhook_endpoint.url"}

    data =
      for d <- Agent.get(agent, & &1) do
        if url?, do: d, else: put_in(d, ["webhook_endpoint", "url"], nil)
      end

    Req.Test.json(conn, %{"data" => data, "next_page_url" => nil})
  end

  defp respond(
         %{method: "POST", request_path: "/v2/core/event_destinations/" <> rest} = conn,
         _,
         _
       )
       when binary_part(rest, byte_size(rest), -5) == "/ping" do
    Req.Test.json(conn, %{"id" => "evt_ping", "type" => "v2.core.event_destination.ping"})
  end

  defp respond(%{method: "POST", request_path: "/v2/core/event_destinations"} = conn, agent, body) do
    created =
      body
      |> Map.drop(["include"])
      |> Map.merge(%{"id" => "ed_new", "status" => "enabled"})

    Agent.update(agent, &[created | &1])
    Req.Test.json(conn, put_in(created, ["webhook_endpoint", "signing_secret"], @stripe_secret))
  end

  defp respond(
         %{method: "POST", request_path: "/v2/core/event_destinations/" <> id} = conn,
         agent,
         body
       ) do
    Agent.update(agent, &Enum.map(&1, fn d -> merge_if(d, id, body) end))
    Req.Test.json(conn, %{"id" => id})
  end

  defp merge_if(%{"id" => id} = destination, id, changes), do: Map.merge(destination, changes)
  defp merge_if(destination, _id, _changes), do: destination

  defp destination(url, overrides) do
    Map.merge(
      %{
        "id" => "ed_existing",
        "status" => "enabled",
        "event_payload" => "thin",
        "enabled_events" => WebhookHandler.subscribed_event_types(),
        "webhook_endpoint" => %{"url" => url}
      },
      overrides
    )
  end

  # What the app writes after storing `secret` for destination `id`.
  defp vouched(%{"id" => id} = destination, secret) do
    check = :crypto.mac(:hmac, :sha256, secret, id) |> Base.encode16(case: :lower)
    Map.put(destination, "metadata", %{"goodbase_secret_check" => check})
  end

  defp step(id, opts \\ []) do
    Enum.find(PaymentsSetup.steps(opts), &(&1.id == id))
  end

  test "creating a destination stores the exact whsec_ Stripe returned",
       %{scope: scope, endpoint: endpoint, url: url} do
    stub_stripe([destination("https://elsewhere.example/hook", %{"id" => "ed_other"})])

    assert %Step{status: :todo, action: :auto} = step("event_destination")
    assert :ok = Setup.run(scope, :payments, "event_destination", %{})

    assert_received {:stripe, "POST", "/v2/core/event_destinations", body, conn}
    assert body["event_payload"] == "thin"
    assert body["include"] == ["webhook_endpoint.signing_secret"]
    assert body["webhook_endpoint"] == %{"url" => url}
    assert body["enabled_events"] == WebhookHandler.subscribed_event_types()

    assert Plug.Conn.get_req_header(conn, "idempotency-key") == [
             "goodbase-event-destination-#{endpoint.id}"
           ]

    assert_received {:stripe, "POST", "/v2/core/event_destinations/ed_new", update, _conn}
    assert update == vouched(%{"id" => "ed_new"}, @stripe_secret) |> Map.delete("id")

    assert {:ok, %{secret: @stripe_secret}} = Inbound.reveal_secret(scope, endpoint.id)
    assert %Step{status: :done, action: nil} = step("event_destination")
  end

  test "an existing destination whose secret this app did not store is never done",
       %{scope: scope, endpoint: endpoint, url: url} do
    for existing <- [
          destination(url, %{}),
          vouched(destination(url, %{}), "whsec_" <> Base.encode64("another-environment"))
        ] do
      stub_stripe([existing])

      assert %Step{status: :blocked, action: nil, detail: detail} = step("event_destination")
      assert detail =~ "Delete it in Stripe Workbench, then click Fix it"
      assert %Step{status: :todo, action: nil} = step("first_event")

      assert {:error, :unknown_step} = Setup.run(scope, :payments, "event_destination", %{})

      assert {:error, :unverified_destination} =
               PaymentsSetup.run(scope, "event_destination", %{})

      refute_received {:stripe, "POST", _path, _body, _conn}
      assert {:ok, %{secret: @old_secret}} = Inbound.reveal_secret(scope, endpoint.id)
    end
  end

  test "a second run against an existing destination makes no create call and keeps the secret",
       %{scope: scope, endpoint: endpoint} do
    stub_stripe([])

    assert :ok = PaymentsSetup.run(scope, "event_destination", %{})
    assert_received {:stripe, "POST", "/v2/core/event_destinations", _body, _conn}
    assert_received {:stripe, "POST", "/v2/core/event_destinations/ed_new", _body, _conn}
    {:ok, before} = Inbound.reveal_secret(scope, endpoint.id)

    assert :ok = PaymentsSetup.run(scope, "event_destination", %{})
    assert_received {:stripe, "GET", "/v2/core/event_destinations", _body, _conn}
    refute_received {:stripe, "POST", _path, _body, _conn}

    assert {:ok, ^before} = Inbound.reveal_secret(scope, endpoint.id)
    assert before.secret == @stripe_secret
  end

  test "a destination missing one event type gets those events added",
       %{scope: scope, endpoint: endpoint, url: url} do
    [dropped | kept] = WebhookHandler.subscribed_event_types()

    stub_stripe([
      vouched(destination(url, %{"enabled_events" => kept ++ ["v1.custom.kept"]}), @old_secret)
    ])

    assert %Step{status: :todo, action: :auto, detail: detail} = step("event_destination")
    assert detail =~ dropped

    assert :ok = Setup.run(scope, :payments, "event_destination", %{})

    assert_received {:stripe, "POST", "/v2/core/event_destinations/ed_existing", body, _conn}
    assert Enum.sort(body["enabled_events"]) == Enum.sort([dropped, "v1.custom.kept" | kept])
    refute_received {:stripe, "POST", "/v2/core/event_destinations", _body, _conn}

    assert {:ok, %{secret: @old_secret}} = Inbound.reveal_secret(scope, endpoint.id)
    assert %Step{status: :done} = step("event_destination")
  end

  test "first_event Fix it pings the destination that sends to the endpoint",
       %{scope: scope, url: url} do
    stub_stripe([
      destination("https://elsewhere.example/hook", %{"id" => "ed_other"}),
      vouched(destination(url, %{}), @old_secret)
    ])

    assert %Step{status: :todo, action: :auto} = step("first_event")
    assert :ok = Setup.run(scope, :payments, "first_event", %{})

    assert_received {:stripe, "POST", "/v2/core/event_destinations/ed_existing/ping", _, _}
    refute_received {:stripe, "POST", "/v2/core/event_destinations/ed_other/ping", _, _}

    # Stripe accepting the ping is not the event arriving.
    assert %Step{status: :todo, detail: "Ping sent at " <> _} = step("first_event")
  end

  test "without a matching destination first_event offers no Fix it", %{scope: scope} do
    stub_stripe([destination("https://elsewhere.example/hook", %{"id" => "ed_other"})])

    assert %Step{status: :todo, action: nil, detail: detail} = step("first_event")
    assert detail =~ "Event Destination"
    assert {:error, :unknown_step} = Setup.run(scope, :payments, "first_event", %{})
    refute_received {:stripe, "POST", _path, _body, _conn}
  end

  test "without a Stripe key no step offers a Fix it that would need the key" do
    config = Application.get_env(:goodbase_payments, GoodBase.Payments.Stripe.Client, [])

    put_env_on_exit(
      :goodbase_payments,
      GoodBase.Payments.Stripe.Client,
      Keyword.delete(config, :secret_key)
    )

    Req.Test.stub(GoodBase.Payments.Stripe, fn _conn -> flunk("Stripe was called") end)

    for remote <- [true, false] do
      steps = PaymentsSetup.steps(remote: remote)
      assert Enum.filter(steps, &(&1.action == :auto)) == []

      assert %Step{status: :blocked, detail: "Set STRIPE_SECRET_KEY first."} =
               Enum.find(steps, &(&1.id == "first_event"))
    end
  end

  test "the webhook endpoint step is blocked while no receiver plug is configured" do
    put_env_on_exit(:goodbase_web, :webhook_receiver_plug, nil)
    stub_stripe([])
    assert %Step{status: :blocked, action: nil} = step("event_destination")
    refute_received {:stripe, _, _, _, _}

    assert %Step{status: :blocked, action: nil, detail: detail} =
             step("webhook_endpoint", remote: false)

    assert detail =~
             "config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug"
  end

  test "a release check resolves catalog prices without the application cache" do
    supervisor = GoodBase.Payments.Supervisor
    cache = GoodBase.Payments.PriceCache
    :ok = Supervisor.terminate_child(supervisor, cache)
    on_exit(fn -> Supervisor.restart_child(supervisor, cache) end)

    put_env_on_exit(:goodbase_payments, GoodBase.Payments,
      plans: [team: [profile: "team", prices: [base: "team_monthly"]]]
    )

    Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
      case conn.request_path do
        "/v1/prices" ->
          Req.Test.json(conn, %{
            "data" => [%{"id" => "price_1", "lookup_key" => "team_monthly", "currency" => "usd"}]
          })

        "/v2/core/event_destinations" ->
          Req.Test.json(conn, %{"data" => []})
      end
    end)

    assert %Step{status: :todo} = step("prices", remote: false)
    assert [%{steps: steps}] = Setup.report()
    assert %Step{status: :done} = Enum.find(steps, &(&1.id == "prices"))
  end

  test "an incomplete or malformed list cannot authorize creating a duplicate", %{scope: scope} do
    for response <- [
          %{"data" => [], "next_page_url" => "/v2/core/event_destinations?page=2"},
          %{"data" => [%{"webhook_endpoint" => %{"url" => nil}}]},
          %{}
        ] do
      Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
        assert conn.method == "GET"
        Req.Test.json(conn, response)
      end)

      assert %Step{status: :error, action: nil} = step("event_destination")
      assert {:error, _} = PaymentsSetup.run(scope, "event_destination", %{})
    end
  end

  test "Stripe error bodies never reach the saved checklist" do
    Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
      conn
      |> Plug.Conn.put_status(401)
      |> Req.Test.json(%{"error" => %{"message" => "Invalid key: sk_test_sensitive"}})
    end)

    assert %Step{status: :error, detail: detail} = step("event_destination")
    assert detail =~ "401"
    refute detail =~ "sk_test_sensitive"
  end

  test "a 403 from Stripe blocks the step on the Event Destinations permission" do
    Req.Test.stub(GoodBase.Payments.Stripe, fn conn ->
      conn
      |> Plug.Conn.put_status(403)
      |> Req.Test.json(%{"error" => %{"type" => "invalid_request_error", "message" => "nope"}})
    end)

    assert %Step{
             status: :blocked,
             action: nil,
             detail: "Restricted key needs Event Destinations: Write"
           } = step("event_destination")
  end

  test "remote: false reports the destination as unknown without calling Stripe" do
    Req.Test.stub(GoodBase.Payments.Stripe, fn _conn -> flunk("Stripe was called") end)

    steps = PaymentsSetup.steps(remote: false)

    assert Enum.map(steps, & &1.id) ==
             ~w(stripe_key prices webhook_endpoint event_destination first_event)

    assert %Step{status: :unknown, required: true} =
             Enum.find(steps, &(&1.id == "event_destination"))
  end

  test "the webhook endpoint step creates the stripe endpoint when none is enabled",
       %{scope: scope, endpoint: endpoint} do
    {:ok, _} = Inbound.disable_endpoint(scope, endpoint.id)

    assert %Step{status: :todo, action: :auto} = step("webhook_endpoint", remote: false)
    assert :ok = Setup.run(scope, :payments, "webhook_endpoint", %{})
    assert %Step{status: :done} = step("webhook_endpoint", remote: false)
  end
end
