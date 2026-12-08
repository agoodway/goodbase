defmodule GoodBaseWeb.CorrelationHookTest do
  use ExUnit.Case, async: true

  alias GoodBaseWeb.CorrelationHook
  alias Phoenix.LiveView.Socket

  defp connected, do: %Socket{transport_pid: self()}
  defp disconnected, do: %Socket{transport_pid: nil}

  setup do
    Logger.metadata(request_id: nil)
  end

  test "sets a request id on a connected socket" do
    socket = connected()
    assert {:cont, ^socket} = CorrelationHook.on_mount(:default, %{}, %{}, socket)

    request_id = Logger.metadata()[:request_id]
    assert request_id =~ ~r/\A[A-Za-z0-9_-]{16}\z/
  end

  test "each connected socket gets its own id" do
    ids =
      for _ <- 1..2 do
        Task.await(
          Task.async(fn ->
            CorrelationHook.on_mount(:default, %{}, %{}, connected())
            Logger.metadata()[:request_id]
          end)
        )
      end

    assert [a, b] = ids
    assert a != b
  end

  test "leaves an existing request id alone" do
    Logger.metadata(request_id: "req-1")
    assert {:cont, _socket} = CorrelationHook.on_mount(:default, %{}, %{}, connected())
    assert Logger.metadata()[:request_id] == "req-1"
  end

  test "sets nothing when the socket is not connected" do
    assert {:cont, _socket} = CorrelationHook.on_mount(:default, %{}, %{}, disconnected())
    assert Logger.metadata()[:request_id] == nil
  end
end
