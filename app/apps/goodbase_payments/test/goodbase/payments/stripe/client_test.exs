defmodule GoodBase.Payments.Stripe.ClientTest do
  use ExUnit.Case, async: true

  alias GoodBase.Payments.Stripe.Client
  alias Plug.Conn.Query

  describe "v1 wire formatting" do
    test "sends form-encoded POST with pinned Stripe-Version, Idempotency-Key, and Stripe-Context" do
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/v1/checkout/sessions"

        assert Plug.Conn.get_req_header(conn, "authorization") == [
                 "Bearer rk_test_goodbase_payments"
               ]

        assert Plug.Conn.get_req_header(conn, "stripe-version") == ["2026-12-16.endive"]
        assert Plug.Conn.get_req_header(conn, "idempotency-key") == ["chk_acct_1"]
        assert Plug.Conn.get_req_header(conn, "stripe-context") == ["acct_connected_1"]

        assert Plug.Conn.get_req_header(conn, "content-type") == [
                 "application/x-www-form-urlencoded"
               ]

        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Query.decode(body)

        assert decoded["mode"] == "subscription"
        assert decoded["metadata"] == %{"account_id" => "acc_123"}
        assert decoded["line_items"] == %{"0" => %{"price" => "price_base", "quantity" => "1"}}

        Req.Test.json(conn, %{
          "id" => "cs_test_123",
          "url" => "https://checkout.stripe.com/c/pay/cs_test_123"
        })
      end)

      assert {:ok, %{"id" => "cs_test_123"}} =
               Client.post(
                 "/v1/checkout/sessions",
                 %{
                   mode: "subscription",
                   metadata: %{account_id: "acc_123"},
                   line_items: [%{price: "price_base", quantity: 1}]
                 },
                 idempotency_key: "chk_acct_1",
                 context: "acct_connected_1"
               )
    end

    test "rejects Idempotency-Key on v1 GET and DELETE" do
      assert_raise ArgumentError, ~r/Idempotency-Key/, fn ->
        Client.get("/v1/customers/cus_1", idempotency_key: "nope")
      end

      assert_raise ArgumentError, ~r/Idempotency-Key/, fn ->
        Client.delete("/v1/customers/cus_1", idempotency_key: "nope")
      end
    end

    test "fetch_prices_by_lookup_keys sends lookup_keys[] and expand[]=data.currency_options" do
      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/v1/prices"
        assert conn.query_string =~ "active=true"
        assert conn.query_string =~ "lookup_keys%5B%5D=team_monthly"
        assert conn.query_string =~ "lookup_keys%5B%5D=team_seat_monthly"
        assert conn.query_string =~ "expand%5B%5D=data.currency_options"

        Req.Test.json(conn, %{
          "data" => [
            %{
              "id" => "price_1",
              "lookup_key" => "team_monthly",
              "currency" => "usd",
              "unit_amount" => 2900
            }
          ]
        })
      end)

      assert {:ok, [%{"id" => "price_1"}]} =
               Client.fetch_prices_by_lookup_keys(["team_monthly", "team_seat_monthly"])
    end
  end

  describe "v2 wire formatting" do
    test "sends JSON body on POST and allows Idempotency-Key on DELETE" do
      Req.Test.expect(GoodBase.Payments.Stripe, 2, fn conn ->
        assert Plug.Conn.get_req_header(conn, "stripe-version") == ["2026-12-16.endive"]

        case conn.method do
          "POST" ->
            assert conn.request_path == "/v2/billing/meter_events"
            assert Plug.Conn.get_req_header(conn, "idempotency-key") == ["meter_1"]
            [content_type] = Plug.Conn.get_req_header(conn, "content-type")
            assert String.starts_with?(content_type, "application/json")
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            assert Jason.decode!(body)["event_name"] == "exports"
            Req.Test.json(conn, %{"identifier" => "meter_1"})

          "DELETE" ->
            assert conn.request_path == "/v2/core/event_destinations/ed_1"
            assert Plug.Conn.get_req_header(conn, "idempotency-key") == ["del_ed_1"]
            Req.Test.json(conn, %{"id" => "ed_1", "deleted" => true})
        end
      end)

      assert {:ok, %{"identifier" => "meter_1"}} =
               Client.post("/v2/billing/meter_events", %{event_name: "exports"},
                 idempotency_key: "meter_1"
               )

      assert {:ok, %{"deleted" => true}} =
               Client.delete("/v2/core/event_destinations/ed_1", idempotency_key: "del_ed_1")
    end

    test "list_v2_events formats created[gte] and types[] and follows next_page_url" do
      since = ~U[2026-12-20 00:00:00Z]

      Req.Test.expect(GoodBase.Payments.Stripe, 2, fn conn ->
        case conn.query_string do
          "page=page_2" ->
            assert conn.request_path == "/v2/core/events"
            Req.Test.json(conn, %{"data" => [%{"id" => "evt_2"}], "next_page_url" => nil})

          qs ->
            assert conn.request_path == "/v2/core/events"
            assert qs =~ "created%5Bgte%5D=2026-12-20T00%3A00%3A00Z"
            assert qs =~ "types%5B%5D=v1.invoice.paid"

            Req.Test.json(conn, %{
              "data" => [%{"id" => "evt_1"}],
              "next_page_url" => "/v2/core/events?page=page_2"
            })
        end
      end)

      assert {:ok, %{"data" => [%{"id" => "evt_1"}], "next_page_url" => next_url}} =
               Client.list_v2_events(created_gte: since, types: ["v1.invoice.paid"])

      assert {:ok, %{"data" => [%{"id" => "evt_2"}], "next_page_url" => nil}} =
               Client.list_v2_events(next_page_url: next_url)
    end
  end

  describe "safety, error classification, and telemetry" do
    test "rejects paths outside /v1/ and /v2/" do
      for bad <- [
            "https://evil.example/v1/customers",
            "//evil.example/v1/customers",
            "/v1/../secret",
            "/v3/customers",
            ""
          ] do
        assert {:error, :invalid_path} = Client.get(bad)
      end
    end

    test "returns {:error, :missing_secret_key} when key is blank" do
      assert {:error, :missing_secret_key} = Client.get("/v1/prices", secret_key: "  ")
    end

    test "classifies 429/5xx as transient and 400/404 as non-transient" do
      Req.Test.expect(GoodBase.Payments.Stripe, 2, fn conn ->
        case conn.request_path do
          "/v1/customers/cus_rate" ->
            conn
            |> Plug.Conn.put_status(429)
            |> Req.Test.json(%{
              "error" => %{"type" => "rate_limit_error", "message" => "slow down"}
            })

          "/v1/customers/cus_missing" ->
            conn
            |> Plug.Conn.put_status(404)
            |> Req.Test.json(%{
              "error" => %{"type" => "invalid_request_error", "code" => "resource_missing"}
            })
        end
      end)

      assert {:error, %{status: 429, transient?: true, type: "rate_limit_error"}} =
               Client.get("/v1/customers/cus_rate")

      assert {:error, %{status: 404, transient?: false, code: "resource_missing"}} =
               Client.get("/v1/customers/cus_missing")
    end

    test "emits telemetry span without leaking secret keys" do
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        ref,
        [:goodbase_payments, :stripe, :request, :stop],
        fn _event, _measurements, metadata, _ -> send(test_pid, {:telemetry, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(ref) end)

      Req.Test.expect(GoodBase.Payments.Stripe, fn conn ->
        Req.Test.json(conn, %{"id" => "cus_1"})
      end)

      assert {:ok, _} = Client.get("/v1/customers/cus_1?expand[]=subscriptions")

      assert_received {:telemetry, meta}
      assert meta.method == :get
      assert meta.api == :v1
      assert meta.path == "/v1/customers/cus_1"
      assert meta.status == 200
      assert meta.result == :ok
      refute inspect(meta) =~ "rk_test_"
    end

    test "list_prices chunks lookup_keys in batches of 10" do
      keys = Enum.map(1..12, &"key_#{&1}")
      test_pid = self()

      Req.Test.expect(GoodBase.Payments.Stripe, 2, fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/v1/prices"
        params = Query.decode(conn.query_string)
        batch = Map.fetch!(params, "lookup_keys")
        assert length(batch) <= 10
        send(test_pid, {:price_batch, batch})

        Req.Test.json(conn, %{
          "data" => Enum.map(batch, &%{"id" => "price_#{&1}", "lookup_key" => &1}),
          "has_more" => false
        })
      end)

      assert {:ok, prices} = Client.fetch_prices_by_lookup_keys(keys)
      assert length(prices) == 12
      assert_received {:price_batch, batch_1}
      assert_received {:price_batch, batch_2}
      assert length(batch_1) == 10
      assert length(batch_2) == 2
    end
  end
end
