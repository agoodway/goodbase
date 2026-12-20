defmodule GoodBaseWeb.DebugLog.RequestContextTest do
  @moduledoc false
  use GoodBaseWeb.ConnCase, async: true

  alias GoodBaseWeb.DebugLog.ExceptionHandler

  @request [:phoenix, :router_dispatch, :exception]

  @doc false
  def project(event, measurements, metadata, pid) do
    send(pid, {:projected, ExceptionHandler.project(event, measurements, metadata)})
  end

  test "a signed-in request that raises in a controller is stored with its user", %{conn: conn} do
    %{conn: conn, user: user} = register_and_log_in_user(%{conn: conn})
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, @request, &__MODULE__.project/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    # The log-in action requires an email and a password; anything else raises.
    assert_error_sent 500, fn -> post(conn, ~p"/users/log-in", %{"user" => %{"foo" => "bar"}}) end

    assert_received {:projected, {:ok, %{level: :error, data: data}}}
    assert data["user_id"] == user.id
    assert data["route"] == "/users/log-in"
    assert data["exception"] == "MatchError"
  end
end
