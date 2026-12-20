defmodule GoodBaseWeb.SessionStatusControllerTest do
  use GoodBaseWeb.ConnCase, async: false
  alias GoodBase.TestEnv

  @origin "https://www.example.org"

  setup do
    TestEnv.put_env_on_exit(:goodbase_web, :session_status_origins, [@origin])
    :ok
  end

  test "returns only session presence to the configured site", %{conn: conn} do
    guest = status(conn, @origin)
    assert json_response(guest, 200) == %{"authenticated" => false}
    assert get_resp_header(guest, "access-control-allow-origin") == [@origin]
    assert get_resp_header(guest, "access-control-allow-credentials") == ["true"]
    assert get_resp_header(guest, "cache-control") == ["private, no-store"]
    assert "Origin" in get_resp_header(guest, "vary")

    %{conn: signed_in} = register_and_log_in_user(%{conn: conn})
    assert json_response(status(signed_in, @origin), 200) == %{"authenticated" => true}
    assert json_response(get(signed_in, "/auth/status"), 200) == %{"authenticated" => true}
    GoodBase.Accounts.delete_user_session_token(get_session(signed_in, :user_token))
    assert json_response(status(signed_in, @origin), 200) == %{"authenticated" => false}
  end

  test "rejects unknown and opaque origins without enabling CORS", %{conn: conn} do
    for origin <- [@origin <> ".other.test", "null"] do
      denied = status(conn, origin)
      assert denied.status == 403
      assert get_resp_header(denied, "access-control-allow-origin") == []
      assert get_resp_header(denied, "access-control-allow-credentials") == []
    end
  end

  test "disabled by default", %{conn: conn} do
    Application.delete_env(:goodbase_web, :session_status_origins)
    assert status(conn, @origin).status == 404
  end

  defp status(conn, origin) do
    conn |> put_req_header("origin", origin) |> get("/auth/status")
  end
end
