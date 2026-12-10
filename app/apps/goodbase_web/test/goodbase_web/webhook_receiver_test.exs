defmodule GoodBaseWeb.WebhookReceiverTest do
  use GoodBaseWeb.ConnCase, async: false

  alias GoodBaseWeb.{ApiAccess, ApiSpec, WebhookReceiver}

  defmodule EchoPlug do
    @behaviour Plug
    import Plug.Conn

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      body =
        Jason.encode!(%{
          path_info: conn.path_info,
          raw_body: conn.assigns[:raw_body],
          too_large: conn.assigns[:raw_body_too_large] == true
        })

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, body)
    end
  end

  setup do
    prev_plug = Application.get_env(:goodbase_web, :webhook_receiver_plug)
    prev_opts = Application.get_env(:goodbase_web, WebhookReceiver)

    on_exit(fn ->
      restore(:webhook_receiver_plug, prev_plug)
      restore(WebhookReceiver, prev_opts)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:goodbase_web, key)
  defp restore(key, val), do: Application.put_env(:goodbase_web, key, val)

  test "returns 404 when no receiver plug is configured", %{conn: conn} do
    Application.delete_env(:goodbase_web, :webhook_receiver_plug)

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/webhooks/in/whin_abc", ~s|{"ok":true}|)

    assert json_response(conn, 404) == %{"errors" => %{"detail" => "Not Found"}}
  end

  test "forwards POST /webhooks/in/* and preserves exact raw bytes", %{conn: conn} do
    Application.put_env(:goodbase_web, :webhook_receiver_plug, EchoPlug)

    raw = ~s|{"b":  2, "a": 1}|

    resp =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/webhooks/in/whin_abc", raw)
      |> json_response(200)

    assert resp["raw_body"] == raw
    assert resp["too_large"] == false
    assert resp["path_info"] == ["webhooks", "in", "whin_abc"]
  end

  test "preserves raw bytes for non-JSON and malformed JSON without crashing Plug.Parsers", %{
    conn: conn
  } do
    Application.put_env(:goodbase_web, :webhook_receiver_plug, EchoPlug)

    plain =
      conn
      |> put_req_header("content-type", "text/plain")
      |> post("/webhooks/in/whin_abc", "hello=world")
      |> json_response(200)

    assert plain["raw_body"] == "hello=world"

    malformed =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/webhooks/in/whin_abc", "{not valid json")
      |> json_response(200)

    assert malformed["raw_body"] == "{not valid json"
    assert malformed["too_large"] == false
  end

  test "flags bodies exceeding max_body_bytes without crashing Plug.Parsers", %{conn: conn} do
    Application.put_env(:goodbase_web, :webhook_receiver_plug, EchoPlug)
    Application.put_env(:goodbase_web, WebhookReceiver, max_body_bytes: 32)

    oversized = ~s|{"data":"#{String.duplicate("x", 64)}"}|

    resp =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/webhooks/in/whin_abc", oversized)
      |> json_response(200)

    assert resp["too_large"] == true
    assert resp["raw_body"] == nil
  end

  test "does not match GET and does not appear in ApiSpec or ApiAccess.keyed_routes", %{
    conn: conn
  } do
    Application.put_env(:goodbase_web, :webhook_receiver_plug, EchoPlug)

    conn = get(conn, "/webhooks/in/whin_abc")
    assert conn.status == 404

    refute Enum.any?(ApiAccess.keyed_routes(), &String.starts_with?(&1.path, "/webhooks/in"))
    refute Enum.any?(Map.keys(ApiSpec.spec().paths), &String.starts_with?(&1, "/webhooks/in"))
  end
end
