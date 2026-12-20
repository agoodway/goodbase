defmodule GoodBase.MCP.AdminTools.DebugLog do
  @moduledoc """
  Optional superadmin MCP tools for querying the debug log (`GoodBase.DebugLog`).

  Include this module in an admin MCP server's `components:`:

      defmodule MyApp.MCP.AdminServer do
        use GoodBase.MCP.Server,
          admin: true,
          name: "my-app-admin",
          version: "1.0.0",
          components: [GoodBase.MCP.AdminTools.DebugLog]
      end

  All tools require `mcp:read` and a superadmin caller on `/admin/mcp`.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.Accounts.Scope
  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.{Entry, Settings}
  alias GoodBase.MCP.{Context, Result}

  access "list_debug_log_events", scope: :read, superadmin: true

  tool "list_debug_log_events",
       "List registered debug log event names and whether debug log capture is enabled" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      with_superadmin(state, fn ->
        Result.ok(%{
          events: DebugLog.events(),
          capture_enabled: Settings.get(:enabled) == true
        })
      end)
    end)
  end

  access "list_debug_log_entries", scope: :read, superadmin: true

  tool "list_debug_log_entries",
       "List installation-wide debug log entries, newest first. Pass next_before as before for the next page, and call get_debug_log_entry for an entry's full payload" do
    param(:event, :string,
      description:
        "Stored event name (e.g. \"goodbase_web.exception\"); see list_debug_log_events"
    )

    param(:level, :string,
      enum: ["debug", "info", "warning", "error"],
      description: "Log severity level"
    )

    param(:account_id, :string, description: "Filter to one account's UUID")
    param(:correlation_id, :string, description: "Filter to one request or job correlation id")
    param(:since, :string, description: "Entries at or after this ISO 8601 time (inclusive)")
    param(:until, :string, description: "Entries at or before this ISO 8601 time (inclusive)")
    param(:before, :string, description: "The next_before cursor from the previous page")
    param(:limit, :integer, default: 20, minimum: 1, maximum: 100)
    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn ->
        case parse_list_options(args) do
          {:ok, opts} ->
            entries = DebugLog.list(opts)
            next_before = if length(entries) == args.limit, do: encode_cursor(List.last(entries))

            Result.ok(%{
              entries: Enum.map(entries, &entry_summary/1),
              next_before: next_before,
              capture_enabled: Settings.get(:enabled) == true
            })

          {:error, message} ->
            Result.error(message)
        end
      end)
    end)
  end

  access "get_debug_log_entry", scope: :read, superadmin: true

  tool "get_debug_log_entry",
       "Fetch one debug log entry by id, including its sanitized payload data" do
    param(:id, :string, required: true, description: "Debug log entry UUID")
    annotations(readOnlyHint: true)

    run(fn %{id: id}, state ->
      with_superadmin(state, fn ->
        case DebugLog.get(id) do
          {:ok, entry} -> Result.ok(entry_detail(entry))
          {:error, :not_found} -> Result.error("Debug log entry not found")
        end
      end)
    end)
  end

  defp with_superadmin(state, fun) do
    if Scope.superadmin?(Context.current().scope) do
      {:ok, fun.(), state}
    else
      {:ok, Result.error("Superadmin access is required"), state}
    end
  end

  defp parse_list_options(args) do
    with {:ok, account_id} <- parse_uuid(args[:account_id], "account_id"),
         {:ok, since} <- parse_datetime(args[:since], "since"),
         {:ok, until} <- parse_datetime(args[:until], "until"),
         {:ok, before} <- decode_cursor(args[:before]) do
      opts =
        [
          event: args[:event],
          level: args[:level],
          account_id: account_id,
          correlation_id: args[:correlation_id],
          since: since,
          until: until,
          before: before,
          limit: args.limit
        ]
        |> Enum.reject(&match?({_, nil}, &1))

      {:ok, opts}
    end
  end

  defp parse_uuid(nil, _field), do: {:ok, nil}

  defp parse_uuid(value, field) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "#{field} must be a valid UUID"}
    end
  end

  defp parse_datetime(nil, _field), do: {:ok, nil}

  defp parse_datetime(value, field) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      {:error, _} ->
        {:error, "#{field} must be an ISO 8601 time, such as 2026-12-10T09:00:00Z"}
    end
  end

  defp encode_cursor(%Entry{occurred_at: at, id: id}) do
    Base.url_encode64("#{DateTime.to_iso8601(at)}|#{id}", padding: false)
  end

  defp decode_cursor(nil), do: {:ok, nil}

  defp decode_cursor(cursor) when is_binary(cursor) do
    with {:ok, raw} <- Base.url_decode64(cursor, padding: false),
         [at_str, id_str] <- String.split(raw, "|", parts: 2),
         {:ok, at, _offset} <- DateTime.from_iso8601(at_str),
         {:ok, id} <- Ecto.UUID.cast(id_str) do
      {:ok, {at, id}}
    else
      _ -> {:error, "before must be a next_before cursor from a previous page"}
    end
  end

  defp entry_summary(%Entry{} = entry) do
    %{
      id: entry.id,
      event: entry.event,
      level: entry.level,
      account_id: entry.account_id,
      correlation_id: entry.correlation_id,
      occurred_at: entry.occurred_at
    }
  end

  defp entry_detail(%Entry{} = entry) do
    entry
    |> entry_summary()
    |> Map.merge(%{
      inserted_at: entry.inserted_at,
      data: entry.data
    })
  end
end
