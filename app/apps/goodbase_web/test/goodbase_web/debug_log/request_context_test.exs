defmodule GoodBaseWeb.DebugLog.RequestContextTest do
  @moduledoc false
  use GoodBaseWeb.ConnCase, async: true

  alias GoodBaseWeb.DebugLog.ExceptionHandler

  @request [:phoenix, :router_dispatch, :exception]

  defmodule FailingController do
    use Phoenix.Controller, formats: [:html]
    import GoodBaseWeb.UserAuth, only: [fetch_current_scope_for_user: 2]

    plug :fetch_current_scope_for_user

    def index(_conn, _params), do: raise("test failure")
  end

  defmodule TestRouter do
    use Phoenix.Router

    Phoenix.Router.get("/failure", FailingController, :index)
  end

  @doc false
  def project(event, measurements, metadata, pid) do
    send(pid, {:projected, ExceptionHandler.project(event, measurements, metadata)})
  end

  test "a signed-in request that raises in a controller is stored with its user" do
    %{conn: conn, user: user} = register_and_log_in_user(%{conn: build_conn(:get, "/failure")})
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, @request, &__MODULE__.project/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    assert_raise Plug.Conn.WrapperError, fn -> TestRouter.call(conn, []) end

    assert_received {:projected, {:ok, %{level: :error, data: data}}}
    assert data["user_id"] == user.id
    assert data["route"] == "/failure"
    assert data["exception"] == "RuntimeError"
  end
end
