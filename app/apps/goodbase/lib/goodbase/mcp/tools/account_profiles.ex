defmodule GoodBase.MCP.Tools.AccountProfiles do
  @moduledoc "Read-only projections for the authenticated account. No tenant selector is accepted."
  use GoodBase.MCP.Tools
  alias GoodBase.AccountProfiles
  alias GoodBase.AccountProfiles.Input
  alias GoodBase.MCP.{Context, Result}

  access "read_effective_profile", scope: :read, permission: nil, service_account: true

  tool "read_effective_profile",
       "List the current account’s effective capabilities, settings and limits" do
    param(:key, :string, description: "Filter by exact key")
    param(:page, :integer, description: "Page number, starting at 1")
    param(:page_size, :integer, description: "Items per page, from 1 to 100")
    annotations(readOnlyHint: true)
    run(fn args, state -> read("read_effective_profile", args, state) end)
  end

  access "read_usage", scope: :read, permission: nil, service_account: true

  tool "read_usage", "Read current usage, remaining balances and reset times" do
    param(:key, :string, description: "Filter by exact key")
    param(:page, :integer, description: "Page number, starting at 1")
    param(:page_size, :integer, description: "Items per page, from 1 to 100")
    annotations(readOnlyHint: true)
    run(fn args, state -> read("read_usage", args, state) end)
  end

  access "read_usage_history", scope: :read, permission: nil, service_account: true

  tool "read_usage_history", "List previous and current meter windows" do
    param(:key, :string, description: "Filter by exact key")
    param(:page, :integer, description: "Page number, starting at 1")
    param(:page_size, :integer, description: "Items per page, from 1 to 100")
    annotations(readOnlyHint: true)
    run(fn args, state -> read("read_usage_history", args, state) end)
  end

  access "list_visible_expirations", scope: :read, permission: nil, service_account: true

  tool "list_visible_expirations", "List upcoming account-visible expirations" do
    param(:key, :string, description: "Filter by exact key")
    param(:page, :integer, description: "Page number, starting at 1")
    param(:page_size, :integer, description: "Items per page, from 1 to 100")
    annotations(readOnlyHint: true)
    run(fn args, state -> read("list_visible_expirations", args, state) end)
  end

  defp read(action, args, state) do
    params =
      args
      |> Map.take([:key, :page, :page_size])
      |> Result.jsonable()
      |> Map.put("action", action)

    with {:ok, query} <- Input.query(params),
         {:ok, data} <- AccountProfiles.query(Context.current().scope, query) do
      {:ok, Result.ok(data), state}
    else
      {:error, reason} ->
        message = Atom.to_string(reason)

        {:ok, Arbor.MCP.Server.Result.error(message, structured_content: %{"error" => message}),
         state}
    end
  end
end
