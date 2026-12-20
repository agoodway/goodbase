defmodule GoodBase.Webhooks.Inbound.VerifierTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias GoodBase.Webhooks.Inbound.{Endpoint, Example, Verifier}
  alias GoodBase.Webhooks.Signature

  defmodule CustomVerifierHandler do
    use GoodBase.Webhooks.Inbound.Handler,
      key: "custom_v",
      name: "Custom",
      verifier: :custom

    @impl true
    def verify(conn, raw_body, secrets) do
      case Plug.Conn.get_req_header(conn, "x-custom-auth") do
        [sig] ->
          if Enum.any?(secrets, &Plug.Crypto.secure_compare(sig, &1 <> ":" <> raw_body)) do
            {:ok, %{external_id: "cust_1", event_type: "custom:ok"}}
          else
            {:error, :bad_custom_sig}
          end

        _ ->
          {:error, :missing_custom}
      end
    end

    @impl true
    def handle_event(_event), do: :ok
  end

  defp conn_with_headers(headers) do
    Enum.reduce(headers, conn(:post, "/webhooks/in/whin_test"), fn {k, v}, c ->
      Plug.Conn.put_req_header(c, k, v)
    end)
  end

  describe ":standard_webhooks" do
    test "verifies valid signature, rejects tampering and stale timestamps, supports rotation" do
      now = ~U[2026-12-10 12:00:00Z]
      ts = DateTime.to_unix(now)
      secret = Endpoint.new_secret(:standard_webhooks)
      prev = Endpoint.new_secret(:standard_webhooks)
      body = ~s|{"type":"example:ping","data":{"ok":true}}|
      id = "msg_123"

      ep = %Endpoint{
        auth_type: :standard_webhooks,
        auth_config: %{},
        secret: secret,
        previous_secret: prev,
        previous_secret_expires_at: DateTime.add(now, 3600, :second)
      }

      sig = Signature.header([secret], id, ts, body)

      c =
        conn_with_headers([
          {"webhook-id", id},
          {"webhook-timestamp", Integer.to_string(ts)},
          {"webhook-signature", sig}
        ])

      assert Verifier.verify(ep, Example, c, body, now: now) == {:ok, %{external_id: id}}

      # Tampered body fails.
      assert Verifier.verify(ep, Example, c, body <> " ", now: now) ==
               {:error, :invalid_signature}

      # Stale timestamp (> 300s) and far-future timestamp fail.
      old_ts = ts - 301
      old_sig = Signature.header([secret], id, old_ts, body)

      old_conn =
        conn_with_headers([
          {"webhook-id", id},
          {"webhook-timestamp", Integer.to_string(old_ts)},
          {"webhook-signature", old_sig}
        ])

      assert Verifier.verify(ep, Example, old_conn, body, now: now) ==
               {:error, :timestamp_expired}

      # Custom tolerance accepts it.
      lenient = %{ep | auth_config: %{"timestamp_tolerance_seconds" => 600}}

      assert Verifier.verify(lenient, Example, old_conn, body, now: now) ==
               {:ok, %{external_id: id}}

      # Missing headers fail.
      assert Verifier.verify(ep, Example, conn_with_headers([]), body, now: now) ==
               {:error, :missing_headers}

      # Previous secret accepted before expiry, rejected after.
      prev_sig = Signature.header([prev], id, ts, body)

      prev_conn =
        conn_with_headers([
          {"webhook-id", id},
          {"webhook-timestamp", Integer.to_string(ts)},
          {"webhook-signature", prev_sig}
        ])

      assert Verifier.verify(ep, Example, prev_conn, body, now: now) == {:ok, %{external_id: id}}

      expired = %{ep | previous_secret_expires_at: DateTime.add(now, -1, :second)}

      assert Verifier.verify(expired, Example, prev_conn, body, now: now) ==
               {:error, :invalid_signature}
    end
  end

  describe ":hmac_sha256" do
    test "verifies hex (case-insensitive) with prefix, base64, timestamp header, and rotation" do
      now = ~U[2026-12-10 12:00:00Z]
      ts = DateTime.to_unix(now)
      secret = "hmac_secret_current"
      prev = "hmac_secret_prev"
      body = ~s|{"hello":"world"}|

      hex_ep = %Endpoint{
        auth_type: :hmac_sha256,
        auth_config: %{
          "header" => "x-hub-signature-256",
          "prefix" => "sha256=",
          "encoding" => "hex"
        },
        secret: secret,
        previous_secret: prev,
        previous_secret_expires_at: DateTime.add(now, 600, :second)
      }

      digest = :hmac |> :crypto.mac(:sha256, secret, body) |> Base.encode16(case: :upper)
      c = conn_with_headers([{"x-hub-signature-256", "sha256=" <> digest}])
      assert Verifier.verify(hex_ep, Example, c, body, now: now) == {:ok, %{}}

      # Wrong prefix rejected.
      bad_prefix = conn_with_headers([{"x-hub-signature-256", digest}])

      assert Verifier.verify(hex_ep, Example, bad_prefix, body, now: now) ==
               {:error, :invalid_signature}

      # Previous secret accepted.
      prev_digest = :hmac |> :crypto.mac(:sha256, prev, body) |> Base.encode16(case: :lower)
      prev_c = conn_with_headers([{"x-hub-signature-256", "sha256=" <> prev_digest}])
      assert Verifier.verify(hex_ep, Example, prev_c, body, now: now) == {:ok, %{}}

      # Base64 + timestamp_header.
      b64_ep = %Endpoint{
        auth_type: :hmac_sha256,
        auth_config: %{
          "header" => "x-sig",
          "prefix" => "",
          "encoding" => "base64",
          "timestamp_header" => "x-ts"
        },
        secret: secret
      }

      b64_digest = :hmac |> :crypto.mac(:sha256, secret, "#{ts}.#{body}") |> Base.encode64()
      b64_c = conn_with_headers([{"x-sig", b64_digest}, {"x-ts", Integer.to_string(ts)}])
      assert Verifier.verify(b64_ep, Example, b64_c, body, now: now) == {:ok, %{}}

      stale_ts = ts - 400

      stale_digest =
        :hmac |> :crypto.mac(:sha256, secret, "#{stale_ts}.#{body}") |> Base.encode64()

      stale_c =
        conn_with_headers([{"x-sig", stale_digest}, {"x-ts", Integer.to_string(stale_ts)}])

      assert Verifier.verify(b64_ep, Example, stale_c, body, now: now) ==
               {:error, :timestamp_expired}
    end
  end

  describe ":bearer and :header_secret" do
    test "bearer accepts current and unexpired previous secret and rejects wrong scheme" do
      now = ~U[2026-12-10 12:00:00Z]

      ep = %Endpoint{
        auth_type: :bearer,
        auth_config: %{},
        secret: "tok_new",
        previous_secret: "tok_old",
        previous_secret_expires_at: DateTime.add(now, 60, :second)
      }

      assert Verifier.verify(
               ep,
               Example,
               conn_with_headers([{"authorization", "Bearer tok_new"}]),
               "",
               now: now
             ) ==
               {:ok, %{}}

      assert Verifier.verify(
               ep,
               Example,
               conn_with_headers([{"authorization", "Bearer tok_old"}]),
               "",
               now: now
             ) ==
               {:ok, %{}}

      assert Verifier.verify(
               ep,
               Example,
               conn_with_headers([{"authorization", "Basic tok_new"}]),
               "",
               now: now
             ) ==
               {:error, :invalid_signature}

      assert Verifier.verify(ep, Example, conn_with_headers([]), "", now: now) ==
               {:error, :missing_headers}
    end

    test "bearer ignores the scheme's case and spaces around the token" do
      ep = %Endpoint{auth_type: :bearer, auth_config: %{}, secret: "tok_new"}

      for header <- ["bearer tok_new", "BEARER tok_new", "Bearer tok_new ", "Bearer   tok_new"] do
        c = conn_with_headers([{"authorization", header}])
        assert {header, Verifier.verify(ep, Example, c, "")} == {header, {:ok, %{}}}
      end
    end

    test "bearer rejects an empty token and several authorization headers" do
      ep = %Endpoint{auth_type: :bearer, auth_config: %{}, secret: "tok_new"}

      for header <- ["Bearer", "Bearer ", "Bearer   "] do
        c = conn_with_headers([{"authorization", header}])
        assert Verifier.verify(ep, Example, c, "") == {:error, :invalid_signature}
      end

      c = conn_with_headers([{"authorization", "Bearer tok_new"}])
      c = %{c | req_headers: [{"authorization", "Bearer tok_new"} | c.req_headers]}
      assert Verifier.verify(ep, Example, c, "") == {:error, :invalid_signature}
    end

    test "bearer ignores spaces around a stored secret and never matches a blank one" do
      ep = %Endpoint{auth_type: :bearer, auth_config: %{}, secret: " tok_new "}
      c = conn_with_headers([{"authorization", "Bearer tok_new"}])
      assert Verifier.verify(ep, Example, c, "") == {:ok, %{}}

      for secret <- ["", "  "], header <- ["Bearer ", "Bearer    ", "Bearer tok_new"] do
        c = conn_with_headers([{"authorization", header}])

        assert Verifier.verify(%{ep | secret: secret}, Example, c, "") ==
                 {:error, :invalid_signature}
      end
    end

    test "header_secret checks configured header" do
      now = ~U[2026-12-10 12:00:00Z]

      ep = %Endpoint{
        auth_type: :header_secret,
        auth_config: %{"header" => "x-my-token"},
        secret: "sec_1"
      }

      assert Verifier.verify(ep, Example, conn_with_headers([{"x-my-token", "sec_1"}]), "",
               now: now
             ) ==
               {:ok, %{}}

      assert Verifier.verify(ep, Example, conn_with_headers([{"x-my-token", "wrong"}]), "",
               now: now
             ) ==
               {:error, :invalid_signature}

      assert Verifier.verify(ep, Example, conn_with_headers([]), "", now: now) ==
               {:error, :missing_headers}
    end
  end

  describe ":custom" do
    test "delegates to handler.verify/3 with active secrets and propagates metadata or error" do
      now = ~U[2026-12-10 12:00:00Z]

      ep = %Endpoint{
        auth_type: :custom,
        auth_config: %{},
        secret: "s2",
        previous_secret: "s1",
        previous_secret_expires_at: DateTime.add(now, 60, :second)
      }

      c = conn_with_headers([{"x-custom-auth", "s1:abc"}])

      assert Verifier.verify(ep, CustomVerifierHandler, c, "abc", now: now) ==
               {:ok, %{external_id: "cust_1", event_type: "custom:ok"}}

      bad = conn_with_headers([{"x-custom-auth", "nope"}])

      assert Verifier.verify(ep, CustomVerifierHandler, bad, "abc", now: now) ==
               {:error, :bad_custom_sig}
    end
  end
end
