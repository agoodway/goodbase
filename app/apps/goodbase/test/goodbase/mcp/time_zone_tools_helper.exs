defmodule GoodBase.MCP.TimeZoneTools do
  @moduledoc "Standard MCP elicitation example for the MRTR tests."

  use GoodBase.MCP.Tools

  alias Arbor.MCP.Server.Context, as: Request
  alias Arbor.MCP.Server.Result, as: ToolResult
  alias GoodBase.Accounts
  alias GoodBase.MCP.{Context, Result}

  access "set_time_zone", scope: :write, permission: "account:manage"

  tool "set_time_zone", "Ask for and update the account's time zone" do
    run(fn _, state ->
      {:ok, time_zone(Request.current()), state}
    end)
  end

  defp time_zone(%{
         protocol_version: "2026-07-28",
         client_capabilities: %{"elicitation" => modes}
       })
       when modes == %{} or is_map(:erlang.map_get("form", modes)) do
    case {Request.request_state(), Request.input_responses()} do
      {nil, nil} -> ask()
      {%{"step" => "time_zone"}, %{"zone" => answer}} -> apply_answer(answer)
      _ -> Result.error("Start a new time zone request.")
    end
  end

  defp time_zone(_), do: Result.error("Change the time zone in account settings.")

  defp ask do
    request = %{
      "method" => "elicitation/create",
      "params" => %{
        "mode" => "form",
        "message" => "Which time zone should this account use?",
        "requestedSchema" => %{
          "type" => "object",
          "properties" => %{
            "time_zone" => %{"type" => "string", "title" => "Time zone (e.g. America/Chicago)"}
          },
          "required" => ["time_zone"]
        }
      }
    }

    ToolResult.input_required(%{"zone" => request}, %{"step" => "time_zone"})
  end

  defp apply_answer(%{"action" => "accept", "content" => %{"time_zone" => zone} = content})
       when is_binary(zone) and map_size(content) == 1 do
    case Accounts.update_account_settings(Context.current().scope, %{time_zone: zone}) do
      {:ok, account} -> Result.ok(%{time_zone: account.time_zone})
      {:error, :unauthorized} -> Result.error("You cannot change account settings.")
      {:error, _changeset} -> Result.error("Enter a valid time zone.")
    end
  end

  defp apply_answer(%{"action" => action}) when action in ["decline", "cancel"],
    do: Result.ok(%{status: action})

  defp apply_answer(_), do: Result.error("Invalid time zone response.")
end
