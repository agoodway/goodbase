defmodule GoodBaseWeb.DebugLog.MCPHandler do
  @moduledoc """
  Stores the MCP requests `GoodBaseWeb.MCP.AuthPlug` authorized in the debug
  log, so an agent's calls can be traced.

  An entry holds the JSON-RPC method, the tool name or resource URI, the
  request id, the user or service account, the OAuth client, and the OpenTelemetry
  `gen_ai.conversation.id` and `gen_ai.tool.call.id` the agent sent in
  `params._meta`. Its account is the MCP endpoint's account, and its
  correlation id the conversation id, so `/admin/debug-log` lists one
  conversation's calls together. Notifications are skipped. Arguments and
  results are never stored.
  """
  @behaviour GoodBase.DebugLog.Handler

  @impl true
  def events, do: [[:goodbase, :mcp, :request]]

  @impl true
  def project(_event, _measurements, %{rpc_id: id} = metadata) when not is_nil(id) do
    {:ok,
     %{
       level: :info,
       account_id: metadata.account_id,
       correlation_id: metadata.conversation_id,
       data: %{
         "method" => metadata.method,
         "name" => metadata.name,
         "rpc_id" => id,
         "user_id" => metadata.user_id,
         "service_account_id" => metadata[:service_account_id],
         "client_id" => metadata.client_id,
         "gen_ai.conversation.id" => metadata.conversation_id,
         "gen_ai.tool.call.id" => metadata.tool_call_id
       }
     }}
  end

  def project(_event, _measurements, _metadata), do: :ignore
end
