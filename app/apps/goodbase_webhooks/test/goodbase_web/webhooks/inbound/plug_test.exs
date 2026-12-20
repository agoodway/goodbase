defmodule GoodBaseWeb.Webhooks.Inbound.PlugTest do
  use GoodBaseWeb.ConnCase, async: false

  import Ecto.Query
  import GoodBase.AccountsFixtures
  import GoodBase.InboundWebhooksFixtures

  alias GoodBase.{RateLimit, Repo}
  alias GoodBase.Webhooks.Inbound.{Endpoint, Event}
  alias GoodBase.Webhooks.Signature
  alias GoodBaseWeb.WebhookReceiver

  defmodule ChallengeAndMetaHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "challenge_meta",
      name: "Challenge & Meta",
      verifier: {:hmac_sha256, header: "x-sig", prefix: "sha256=", encoding: :hex}

    @impl true
    def handle_challenge(_conn, _raw, %{"challenge" => value}) do
      {:respond, 200, [{"content-type", "text/plain"}], value}
    end

    def handle_challenge(_conn, _raw, _payload), do: :continue

    @impl true
    def extract_metadata(conn, payload) do
      id = List.first(Plug.Conn.get_req_header(conn, "x-delivery-id"))
      type = if is_map(payload), do: payload["kind"], else: "raw:text"
      %{external_id: id, event_type: type}
    end

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule HeaderSecretHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "header_sec",
      name: "Header Secret",
      verifier: {:header_secret, header: "x-my-secret"}

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule BearerHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "bearer_h",
      name: "Bearer",
      verifier: :bearer

    @impl true
    def handle_event(_event), do: :ok
  end

  defmodule InstallOnlyPlugHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "install_only_plug",
      name: "Install Only Plug",
      scope: :installation

    @impl true
    def handle_event(_event), do: :ok
  end

  setup do
    prev_plug = Application.get_env(:goodbase_web, :webhook_receiver_plug)
    prev_receiver = Application.get_env(:goodbase_web, WebhookReceiver)
    prev_inbound = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound)
    prev_rl = Application.get_env(:goodbase, GoodBase.RateLimit)

    Application.put_env(:goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug)

    Application.put_env(:goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [
        GoodBase.Webhooks.Inbound.Example,
        ChallengeAndMetaHandler,
        HeaderSecretHandler,
        BearerHandler,
        InstallOnlyPlugHandler
      ]
    )

    test_pid = self()
    handler_id = "inbound-plug-test-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [
        [:goodbase_webhooks, :inbound, :received],
        [:goodbase_webhooks, :inbound, :duplicate],
        [:goodbase_webhooks, :inbound, :challenge],
        [:goodbase_webhooks, :inbound, :rejected]
      ],
      fn event, measurements, metadata, _config ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler_id)
      restore(:goodbase_web, :webhook_receiver_plug, prev_plug)
      restore(:goodbase_web, WebhookReceiver, prev_receiver)
      restore(:goodbase_webhooks, GoodBase.Webhooks.Inbound, prev_inbound)
      restore(:goodbase, GoodBase.RateLimit, prev_rl)
      RateLimit.reset()
    end)

    :ok
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, val), do: Application.put_env(app, key, val)

  defp post_standard_webhook(conn, endpoint, id, body, opts \\ []) do
    ts = Keyword.get(opts, :timestamp, DateTime.to_unix(DateTime.utc_now()))
    sig = Keyword.get(opts, :signature, Signature.header([endpoint.secret], id, ts, body))

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("webhook-id", id)
    |> put_req_header("webhook-timestamp", Integer.to_string(ts))
    |> put_req_header("webhook-signature", sig)
    |> post("/webhooks/in/#{endpoint.token}", body)
  end

  test "accepts signed Standard Webhooks POST, enqueues ProcessJob, and deduplicates retries", %{
    conn: conn
  } do
    ep = inbound_endpoint_fixture()
    body = ~s|{"type": "example:ping",  "data": {"n": 1}}|

    resp = conn |> post_standard_webhook(ep, "msg_abc", body) |> json_response(200)
    assert %{"id" => event_id, "status" => "accepted"} = resp

    event = Repo.get!(Event, event_id)
    assert event.raw_body == body
    assert event.external_id == "msg_abc"
    assert event.event_type == "example:ping"
    assert event.status == :pending

    reloaded = Repo.get!(Endpoint, ep.id)
    assert %DateTime{} = reloaded.last_received_at

    assert Repo.aggregate(
             from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
             :count
           ) == 1

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :received], %{count: 1},
                    %{endpoint_id: ep_id, event_id: ^event_id, external_id: "msg_abc"}}

    assert ep_id == ep.id

    # Duplicate retry returns 200 without creating a second event or job.
    dup = build_conn() |> post_standard_webhook(ep, "msg_abc", body) |> json_response(200)
    assert dup == %{"status" => "duplicate"}
    assert Repo.aggregate(Event, :count) == 1

    assert Repo.aggregate(
             from(r in "runs", prefix: "pgflow", where: r.flow_slug == "webhook_inbound_process"),
             :count
           ) == 1

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :duplicate], %{count: 1},
                    %{external_id: "msg_abc"}}
  end

  test "strips authorization, cookie, and configured header_secret headers before storing", %{
    conn: conn
  } do
    bearer_ep = inbound_endpoint_fixture(handler: "bearer_h", auth_type: :bearer, secret: "tok_1")

    %{"id" => id1} =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer tok_1")
      |> put_req_header("cookie", "session=secret")
      |> put_req_header("x-keep", "yes")
      |> post("/webhooks/in/#{bearer_ep.token}", ~s|{"a":1}|)
      |> json_response(200)

    ev1 = Repo.get!(Event, id1)
    refute Map.has_key?(ev1.headers, "authorization")
    refute Map.has_key?(ev1.headers, "cookie")
    assert ev1.headers["x-keep"] == "yes"

    header_ep =
      inbound_endpoint_fixture(
        handler: "header_sec",
        auth_type: :header_secret,
        auth_config: %{"header" => "x-my-secret"},
        secret: "sec_99"
      )

    %{"id" => id2} =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-my-secret", "sec_99")
      |> put_req_header("x-trace", "abc")
      |> post("/webhooks/in/#{header_ep.token}", ~s|{"b":2}|)
      |> json_response(200)

    ev2 = Repo.get!(Event, id2)
    refute Map.has_key?(ev2.headers, "x-my-secret")
    assert ev2.headers["x-trace"] == "abc"
  end

  test "rejected requests write zero events to Postgres and emit telemetry", %{conn: conn} do
    ep = inbound_endpoint_fixture()
    disabled = inbound_endpoint_fixture(enabled: false)

    # Unknown token -> 404
    assert conn
           |> put_req_header("content-type", "application/json")
           |> post("/webhooks/in/whin_unknown", "{}")
           |> json_response(404)

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :rejected], _,
                    %{reason: :unknown_endpoint, status: 404}}

    # Disabled endpoint -> 404
    assert build_conn()
           |> post_standard_webhook(disabled, "m1", "{}")
           |> json_response(404)

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :rejected], _,
                    %{reason: :endpoint_disabled, status: 404}}

    # Bad signature -> 401
    assert build_conn()
           |> post_standard_webhook(ep, "m2", "{}", signature: "v1,bad")
           |> json_response(401)

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :rejected], _,
                    %{reason: :invalid_signature, status: 401}}

    # Expired timestamp -> 401
    old_ts = DateTime.to_unix(DateTime.utc_now()) - 600

    assert build_conn()
           |> post_standard_webhook(ep, "m3", "{}", timestamp: old_ts)
           |> json_response(401)

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :rejected], _,
                    %{reason: :timestamp_expired, status: 401}}

    # Malformed JSON (even when validly signed!) -> 400
    assert build_conn()
           |> post_standard_webhook(ep, "m4", "{not json")
           |> json_response(400)

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :rejected], _,
                    %{reason: :invalid_json, status: 400}}

    # Oversized body -> 413
    Application.put_env(:goodbase_web, WebhookReceiver, max_body_bytes: 32)

    assert build_conn()
           |> put_req_header("content-type", "application/json")
           |> post("/webhooks/in/#{ep.token}", String.duplicate("a", 64))
           |> json_response(413)

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :rejected], _,
                    %{reason: :payload_too_large, status: 413}}

    assert Repo.aggregate(Event, :count) == 0
  end

  test "enforces rate limiting and sets retry-after without writing to Postgres" do
    ep = inbound_endpoint_fixture()
    RateLimit.reset()

    Application.put_env(:goodbase, GoodBase.RateLimit,
      enabled: true,
      buckets: [inbound_webhook_endpoint: [window_seconds: 60, limit: 1]]
    )

    body = ~s|{"type":"example:ping"}|
    assert build_conn() |> post_standard_webhook(ep, "r1", body) |> json_response(200)

    limited = build_conn() |> post_standard_webhook(ep, "r2", body)
    assert json_response(limited, 429) == %{"error" => "rate_limited"}
    assert [retry_after] = get_resp_header(limited, "retry-after")
    assert String.to_integer(retry_after) >= 1

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :rejected], _,
                    %{reason: :rate_limited_endpoint, status: 429}}

    assert Repo.aggregate(Event, :count) == 1
  end

  test "supports handle_challenge/3, extract_metadata/2, and non-JSON payloads" do
    ep =
      inbound_endpoint_fixture(
        handler: "challenge_meta",
        auth_type: :hmac_sha256,
        auth_config: %{"header" => "x-sig", "prefix" => "sha256=", "encoding" => "hex"},
        secret: "s_hmac"
      )

    sign = fn body ->
      "sha256=" <> (:hmac |> :crypto.mac(:sha256, "s_hmac", body) |> Base.encode16(case: :lower))
    end

    # Challenge responds synchronously without inserting an event.
    challenge_body = ~s|{"challenge":"verify-me-123"}|

    challenge_resp =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-sig", sign.(challenge_body))
      |> post("/webhooks/in/#{ep.token}", challenge_body)

    assert response(challenge_resp, 200) == "verify-me-123"
    assert get_resp_header(challenge_resp, "x-content-type-options") == ["nosniff"]
    assert [content_type] = get_resp_header(challenge_resp, "content-type")
    assert String.starts_with?(content_type, "text/plain")
    assert Repo.aggregate(Event, :count) == 0

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :challenge], %{count: 1},
                    %{status: 200}}

    # Regular JSON uses extract_metadata/2.
    json_body = ~s|{"kind":"custom:created"}|

    %{"id" => json_id} =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-sig", sign.(json_body))
      |> put_req_header("x-delivery-id", "del_77")
      |> post("/webhooks/in/#{ep.token}", json_body)
      |> json_response(200)

    ev = Repo.get!(Event, json_id)
    assert ev.external_id == "del_77"
    assert ev.event_type == "custom:created"

    # Non-JSON payload stores exact raw_body.
    text_body = "plain text body"

    %{"id" => text_id} =
      build_conn()
      |> put_req_header("content-type", "text/plain")
      |> put_req_header("x-sig", sign.(text_body))
      |> put_req_header("x-delivery-id", "del_78")
      |> post("/webhooks/in/#{ep.token}", text_body)
      |> json_response(200)

    ev_text = Repo.get!(Event, text_id)
    assert ev_text.raw_body == text_body
    assert ev_text.event_type == "raw:text"
  end

  test "account-scoped receivers bind events to their owner, allow same external_id across receivers, and reject withdrawn handlers" do
    account_a = account_fixture()
    account_b = account_fixture()

    ep_a = inbound_endpoint_fixture(account_id: account_a.id, handler: "example")
    ep_b = inbound_endpoint_fixture(account_id: account_b.id, handler: "example")

    # Payload names account B, but event sent to A's receiver stays scoped to A.
    body = Jason.encode!(%{"type" => "example:ping", "account_id" => account_b.id})

    %{"id" => id_a, "status" => "accepted"} =
      build_conn()
      |> post_standard_webhook(ep_a, "shared_ext_1", body)
      |> json_response(200)

    ev_a = Repo.get!(Event, id_a)
    assert ev_a.account_id == account_a.id
    assert ev_a.endpoint_id == ep_a.id

    # Same external_id on B's receiver is accepted independently.
    %{"id" => id_b, "status" => "accepted"} =
      build_conn()
      |> post_standard_webhook(ep_b, "shared_ext_1", body)
      |> json_response(200)

    ev_b = Repo.get!(Event, id_b)
    assert ev_b.account_id == account_b.id
    assert ev_b.endpoint_id == ep_b.id
    assert id_a != id_b

    # Account endpoint whose handler is no longer account-eligible rejects with 404 and writes no event.
    withdrawn_ep =
      inbound_endpoint_fixture(account_id: account_a.id, handler: "install_only_plug")

    before_count = Repo.aggregate(Event, :count)

    assert build_conn()
           |> post_standard_webhook(withdrawn_ep, "w_1", body)
           |> json_response(404)

    assert_receive {:telemetry, [:goodbase_webhooks, :inbound, :rejected], %{count: 1},
                    %{
                      account_id: rejected_acct,
                      endpoint_id: rejected_ep,
                      reason: :ineligible_handler,
                      status: 404
                    }}

    assert rejected_acct == account_a.id
    assert rejected_ep == withdrawn_ep.id
    assert Repo.aggregate(Event, :count) == before_count
  end
end
