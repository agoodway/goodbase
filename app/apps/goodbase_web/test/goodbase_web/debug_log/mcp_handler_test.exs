defmodule GoodBaseWeb.DebugLog.MCPHandlerTest do
  use ExUnit.Case, async: true

  alias GoodBase.DebugLog.{Registry, Submission}
  alias GoodBaseWeb.DebugLog.MCPHandler

  @event [:goodbase, :mcp, :request]
  @account_id "6f2c1c1e-0d0b-4a53-9a0f-1c7f1b1f0a02"

  defp metadata(extra \\ %{}) do
    Map.merge(
      %{
        account_id: @account_id,
        user_id: "6f2c1c1e-0d0b-4a53-9a0f-1c7f1b1f0a01",
        client_id: "6f2c1c1e-0d0b-4a53-9a0f-1c7f1b1f0a03",
        method: "tools/call",
        name: "add_note",
        rpc_id: 7,
        conversation_id: "conv_123",
        tool_call_id: "call_456"
      },
      extra
    )
  end

  test "is registered at boot" do
    assert MCPHandler in Registry.handlers()
  end

  test "a request becomes an entry correlated by its conversation, with the gen_ai ids kept" do
    assert {:ok, attrs} = Submission.build(MCPHandler, @event, %{system_time: 1}, metadata())

    assert attrs.event == "goodbase.mcp.request"
    assert attrs.level == "info"
    assert attrs.account_id == @account_id
    assert attrs.correlation_id == "conv_123"

    assert %{
             "method" => "tools/call",
             "name" => "add_note",
             "rpc_id" => 7,
             "client_id" => "6f2c1c1e-0d0b-4a53-9a0f-1c7f1b1f0a03",
             "gen_ai.conversation.id" => "conv_123",
             "gen_ai.tool.call.id" => "call_456"
           } = attrs.data
  end

  test "a service account's request names it instead of a user" do
    id = "6f2c1c1e-0d0b-4a53-9a0f-1c7f1b1f0a04"

    assert {:ok, %{data: %{"user_id" => nil, "service_account_id" => ^id}}} =
             MCPHandler.project(@event, %{}, metadata(%{user_id: nil, service_account_id: id}))
  end

  test "a notification is skipped" do
    assert MCPHandler.project(@event, %{}, metadata(%{rpc_id: nil})) == :ignore
  end
end
