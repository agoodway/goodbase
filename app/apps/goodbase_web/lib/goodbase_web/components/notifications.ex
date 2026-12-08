defmodule GoodBaseWeb.Components.Notifications do
  @moduledoc """
  Notification UI shared by the header bell (`GoodBaseWeb.NotificationBell`)
  and the inbox page (`GoodBaseWeb.NotificationsLive`).
  """
  use GoodBaseWeb, :html

  @doc """
  One notification: its title, body, kind label and relative time, with an
  unread dot. With a path it links through the inbox's `open` route, which
  marks it read on the server before following it. `mark_read` is the
  event of its \"Mark read\" control, sent to `target`.
  """
  attr :id, :string, required: true

  attr :item, :map,
    required: true,
    doc: "an item from `GoodBase.Notifications.list_notifications/2`"

  attr :account, :map, required: true
  attr :mark_read, :string, default: "mark_read"
  attr :target, :any, default: nil
  attr :compact, :boolean, default: false

  def notification_item(assigns) do
    assigns =
      assign(assigns,
        notification: assigns.item.notification,
        rendered: assigns.item.rendered,
        unread?: is_nil(assigns.item.notification.read_at)
      )

    ~H"""
    <li
      id={@id}
      class={["flex items-start gap-3", if(@compact, do: "px-3 py-2.5", else: "px-4 py-3")]}
      data-unread={@unread? && "true"}
    >
      <span
        class={[
          "mt-1.5 size-2 shrink-0 rounded-full",
          if(@unread?, do: "bg-primary", else: "bg-transparent")
        ]}
        aria-hidden="true"
      />
      <div class="min-w-0 flex-1 space-y-1">
        <p class={["text-sm", @unread? && "font-semibold"]}>
          <.link
            :if={@rendered.path}
            id={"#{@id}-link"}
            navigate={~p"/dashboard/accounts/#{@account.slug}/notifications/#{@notification.id}/open"}
            class="hover:underline"
          >
            {@rendered.title}
          </.link>
          <span :if={!@rendered.path}>{@rendered.title}</span>
          <span :if={@unread?} class="sr-only">(unread)</span>
        </p>
        <p :if={@rendered.body} class="text-sm text-muted">{@rendered.body}</p>
        <div class="flex flex-wrap items-center gap-2">
          <.status_badge kind="neutral">{@item.kind.label}</.status_badge>
          <time
            datetime={DateTime.to_iso8601(@notification.inserted_at)}
            class="font-mono text-xs text-muted"
          >
            {relative_time(@notification.inserted_at)}
          </time>
        </div>
      </div>
      <.button
        :if={@unread?}
        id={"#{@id}-mark-read"}
        type="button"
        variant="ghost"
        size="sm"
        phx-click={@mark_read}
        phx-value-id={@notification.id}
        phx-target={@target}
      >
        Mark read
      </.button>
    </li>
    """
  end

  @doc ~s(A short relative time: "just now", "5m ago", "3h ago", "2d ago", or the date.)
  @spec relative_time(DateTime.t(), DateTime.t()) :: String.t()
  def relative_time(at, now \\ DateTime.utc_now()) do
    seconds = DateTime.diff(now, at)

    cond do
      seconds < 60 -> "just now"
      seconds < 3_600 -> "#{div(seconds, 60)}m ago"
      seconds < 86_400 -> "#{div(seconds, 3_600)}h ago"
      seconds < 7 * 86_400 -> "#{div(seconds, 86_400)}d ago"
      true -> Calendar.strftime(at, "%Y-%m-%d")
    end
  end
end
