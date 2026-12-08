defmodule GoodBaseWeb.Admin.DebugLogLive.Show do
  @moduledoc """
  One debug log entry: its envelope fields and its stored payload as JSON.

  An unknown or malformed id answers 404.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.Admin.DebugLogLive.Index, only: [level: 1, format_time: 1]

  alias GoodBase.Accounts
  alias GoodBase.DebugLog

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case DebugLog.get(id) do
      {:ok, entry} ->
        {:ok,
         assign(socket,
           page_title: entry.event,
           entry: entry,
           account_name: account_name(entry.account_id),
           json: Jason.encode!(entry.data, pretty: true)
         )}

      {:error, :not_found} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  defp account_name(nil), do: nil
  defp account_name(account_id), do: Accounts.account_names([account_id])[account_id]

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Debug log entry"
      active={:debug_log}
    >
      <:actions>
        <.link id="debug-log-back" navigate={~p"/admin/debug-log"} class="btn btn-ghost">
          <.icon name="hero-arrow-left" class="size-4" /> All entries
        </.link>
      </:actions>

      <p id="debug-log-event-name" class="font-mono text-base">{@entry.event}</p>

      <dl
        id="debug-log-entry"
        class="grid grid-cols-[8rem_1fr] gap-x-4 gap-y-2.5 rounded-xl border border-base-300/60 bg-base-100 px-5 py-4 text-sm"
      >
        <dt class="text-base-content/50">Event</dt>
        <dd class="font-mono text-xs leading-5">{@entry.event}</dd>

        <dt class="text-base-content/50">Level</dt>
        <dd><.level level={@entry.level} /></dd>

        <dt class="text-base-content/50">Occurred (UTC)</dt>
        <dd class="font-mono text-xs leading-5 tabular-nums">{format_time(@entry.occurred_at)}</dd>

        <dt class="text-base-content/50">Stored (UTC)</dt>
        <dd class="font-mono text-xs leading-5 tabular-nums">{format_time(@entry.inserted_at)}</dd>

        <dt class="text-base-content/50">Account</dt>
        <dd>
          <.link
            :if={@entry.account_id}
            id="debug-log-account-link"
            navigate={~p"/admin/debug-log?#{[account: "eq." <> @entry.account_id]}"}
            class="hover:underline"
            title="Show this account's entries"
          >
            {@account_name || @entry.account_id}
          </.link>
          <span :if={!@entry.account_id}>—</span>
        </dd>

        <dt class="text-base-content/50">Correlation</dt>
        <dd>
          <.link
            :if={@entry.correlation_id}
            id="debug-log-correlation-link"
            navigate={~p"/admin/debug-log?#{[correlation: "eq." <> @entry.correlation_id]}"}
            class="font-mono text-xs leading-5 hover:underline"
            title="Show entries with this correlation id"
          >
            {@entry.correlation_id}
          </.link>
          <span :if={!@entry.correlation_id}>—</span>
        </dd>

        <dt class="text-base-content/50">Id</dt>
        <dd class="font-mono text-xs leading-5 text-base-content/70">{@entry.id}</dd>
      </dl>

      <pre
        id="debug-log-data"
        class="overflow-x-auto rounded-xl border border-base-300/60 bg-base-200/50 px-5 py-4 font-mono text-xs leading-5"
      >{@json}</pre>
    </Layouts.admin>
    """
  end
end
