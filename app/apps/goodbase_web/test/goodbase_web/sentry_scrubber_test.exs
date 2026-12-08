defmodule GoodBaseWeb.SentryScrubberTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias GoodBaseWeb.SentryScrubber

  @token_body %{
    "grant_type" => "authorization_code",
    "code" => "the-code",
    "code_verifier" => "the-verifier",
    "client_id" => "11111111-1111-4111-8111-111111111111",
    "client_secret" => "the-client-secret",
    "refresh_token" => "the-refresh-token",
    "redirect_uri" => "http://127.0.0.1/callback",
    "nested" => %{"access_token" => "the-access-token", "password" => "pw"}
  }

  defp conn_with(params) do
    conn = conn(:post, "/oauth/token", params)
    %{conn | params: params, body_params: params}
  end

  test "the body scrubber hides every OAuth secret in a token-endpoint body" do
    scrubbed = SentryScrubber.body_scrubber(conn_with(@token_body))

    for key <- ~w(code code_verifier client_secret refresh_token) do
      refute scrubbed[key] == @token_body[key], "#{key} reached Sentry"
    end

    refute scrubbed["nested"]["access_token"] == "the-access-token"
    refute scrubbed["nested"]["password"] == "pw"

    assert scrubbed["grant_type"] == "authorization_code"
    assert scrubbed["client_id"] == @token_body["client_id"]
    assert scrubbed["redirect_uri"] == "http://127.0.0.1/callback"
    refute inspect(scrubbed) =~ "the-"
  end

  # The endpoint keeps Sentry's default header scrubber, which already drops
  # these; this pins that down.
  test "the default header scrubber drops authorization and cookies" do
    conn =
      conn_with(%{})
      |> Plug.Conn.put_req_header("authorization", "Bearer the-token")
      |> Plug.Conn.put_req_header("cookie", "_key=value")
      |> Plug.Conn.put_req_header("accept", "application/json")

    headers = Sentry.PlugContext.default_header_scrubber(conn)

    refute Map.has_key?(headers, "authorization")
    refute Map.has_key?(headers, "cookie")
    assert headers["accept"] == "application/json"
  end

  test "Phoenix's parameter filter hides the same keys in logs" do
    filtered = Phoenix.Logger.filter_values(@token_body)

    for key <- ~w(code code_verifier client_secret refresh_token) do
      assert filtered[key] == "[FILTERED]", "#{key} reaches the log"
    end

    assert filtered["nested"]["access_token"] == "[FILTERED]"
    assert filtered["grant_type"] == "authorization_code"
  end
end
