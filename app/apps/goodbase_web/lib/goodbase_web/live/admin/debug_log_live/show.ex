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
        <.button
          id="debug-log-back"
          navigate={~p"/admin/debug-log"}
          variant="ghost"
          size="sm"
          icon="hero-arrow-left-mini"
        >
          All entries
        </.button>
      </:actions>

      <p id="debug-log-event-name" class="font-mono text-base">{@entry.event}</p>

      <.panel id="debug-log-entry" title="Entry" icon="hero-document-text">
        <.list>
          <:item title="Event"><span class="font-mono">{@entry.event}</span></:item>
          <:item title="Level"><.level level={@entry.level} /></:item>
          <:item title="Occurred (UTC)">
            <span class="font-mono tabular-nums">{format_time(@entry.occurred_at)}</span>
          </:item>
          <:item title="Stored (UTC)">
            <span class="font-mono tabular-nums">{format_time(@entry.inserted_at)}</span>
          </:item>
          <:item title="Account">
            <.text_link
              :if={@entry.account_id}
              id="debug-log-account-link"
              navigate={~p"/admin/debug-log?#{[account: "eq." <> @entry.account_id]}"}
              title="Show this account's entries"
            >
              {@account_name || @entry.account_id}
            </.text_link>
            <span :if={!@entry.account_id}>—</span>
          </:item>
          <:item title="Correlation">
            <span :if={@entry.correlation_id} class="font-mono">
              <.text_link
                id="debug-log-correlation-link"
                navigate={~p"/admin/debug-log?#{[correlation: "eq." <> @entry.correlation_id]}"}
                title="Show entries with this correlation id"
              >
                {@entry.correlation_id}
              </.text_link>
            </span>
            <span :if={!@entry.correlation_id}>—</span>
          </:item>
          <:item title="Id"><span class="font-mono text-muted">{@entry.id}</span></:item>
        </.list>
      </.panel>

      <.code_block id="debug-log-data" title="Data">
        <:source>{@json}</:source>
      </.code_block>
    </Layouts.admin>
    """
  end
end
