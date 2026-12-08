defmodule GoodBaseWeb.Admin.DebugLogLive.Index do
  @moduledoc """
  The debug log: stored telemetry events, newest first, for superadmins.

  Filters are a LiveFilter bar, and live in the URL query string in its
  PostgREST form (`level=eq.error`, `event=eq.<name>`, `account=eq.<uuid>`,
  `correlation=eq.<id>`, `from=gte.<time>`, `to=lte.<time>`), so a filtered
  view can be shared. A filter whose operator or value is not usable is
  ignored and the others still apply.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Accounts
  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.Settings

  @page_size 50
  @levels ~w(debug info warning error)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "Debug log", capture_enabled?: Settings.get(:enabled) == true)
     |> stream_configure(:entries, dom_id: &"entry-#{&1.id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    config = filter_config(params)
    {parsed, _other_params} = params |> string_params() |> LiveFilter.from_params(config)
    filters = offered_filters(parsed)

    {:noreply,
     socket
     |> LiveFilter.init(config, filters)
     |> assign(list_options: list_options(filters))
     |> load_page(nil)}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: ~p"/admin/debug-log?#{params}")}
  end

  @impl true
  def handle_event("load-more", _params, socket) do
    {:noreply, load_page(socket, socket.assigns.cursor)}
  end

  # Loads one page into the stream: the first when `cursor` is nil (replacing
  # what is shown), otherwise the page after `cursor` (appended).
  defp load_page(socket, cursor) do
    entries =
      DebugLog.list(socket.assigns.list_options ++ [before: cursor, limit: @page_size])

    names =
      entries
      |> Enum.map(& &1.account_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Accounts.account_names()

    rows = Enum.map(entries, &row(&1, names))

    next_cursor =
      case List.last(entries) do
        last when length(entries) == @page_size -> {last.occurred_at, last.id}
        _short_page -> nil
      end

    socket
    |> assign(cursor: next_cursor)
    |> assign(empty?: if(cursor, do: false, else: entries == []))
    |> stream(:entries, rows, reset: is_nil(cursor))
  end

  defp row(entry, names) do
    %{
      id: entry.id,
      occurred_at: entry.occurred_at,
      level: entry.level,
      event: entry.event,
      account: account_label(entry.account_id, names),
      correlation_id: entry.correlation_id
    }
  end

  # The name when the account exists, the raw id when it no longer does.
  defp account_label(nil, _names), do: nil
  defp account_label(account_id, names), do: Map.get(names, account_id, account_id)

  ## Filters

  # Each filter offers one operator. The event options are the registered
  # events, plus the one being filtered by when its handler is no longer
  # registered but its entries remain.
  defp filter_config(params) do
    [
      LiveFilter.select(:level,
        label: "Level",
        operators: [:eq],
        options: @levels,
        always_on: true
      ),
      LiveFilter.select(:event,
        label: "Event",
        operators: [:eq],
        options: event_options(params["event"]),
        always_on: true
      ),
      LiveFilter.text(:account,
        label: "Account id",
        operators: [:eq],
        default_operator: :eq,
        mode: :command
      ),
      LiveFilter.text(:correlation,
        label: "Correlation id",
        operators: [:eq],
        default_operator: :eq,
        mode: :command
      ),
      LiveFilter.datetime(:from,
        label: "From (UTC)",
        operators: [:gte],
        default_operator: :gte,
        query_field: :occurred_at,
        time_format: :twenty_four_hour
      ),
      LiveFilter.datetime(:to,
        label: "To (UTC)",
        operators: [:lte],
        default_operator: :lte,
        query_field: :occurred_at,
        time_format: :twenty_four_hour
      )
    ]
  end

  defp event_options("eq." <> event) when event != "" do
    if String.valid?(event) and not String.contains?(event, <<0>>),
      do: Enum.sort(Enum.uniq([event | DebugLog.events()])),
      else: Enum.sort(DebugLog.events())
  end

  defp event_options(_param), do: Enum.sort(DebugLog.events())

  # LiveFilter reads string values only; `?event[]=a` is not a filter.
  defp string_params(params), do: Map.filter(params, fn {_key, value} -> is_binary(value) end)

  # Keeps the filters whose operator the bar offers. A value that cannot be
  # used (a half-typed account id, say) stays in the bar and filters nothing.
  defp offered_filters(filters) do
    Enum.flat_map(filters, fn filter ->
      cond do
        filter.operator in filter.config.operators -> [filter]
        filter.config.always_on -> [LiveFilter.Filter.new(filter.config)]
        true -> []
      end
    end)
  end

  defp list_options(filters) do
    for filter <- filters, {:ok, option} <- [list_option(filter)], do: option
  end

  defp list_option(%{field: :level, operator: :eq, value: level}) when level in @levels,
    do: {:ok, {:level, level}}

  defp list_option(%{field: :account, operator: :eq, value: <<_::binary-size(36)>> = id}) do
    with {:ok, account_id} <- Ecto.UUID.cast(id), do: {:ok, {:account_id, account_id}}
  end

  defp list_option(%{field: :event, operator: :eq, value: value}),
    do: text_option(:event, value)

  defp list_option(%{field: :correlation, operator: :eq, value: value}),
    do: text_option(:correlation_id, value)

  defp list_option(%{field: :from, operator: :gte, value: value}) do
    with {:ok, time} <- parse_time(value), do: {:ok, {:since, time}}
  end

  # The picker gives times to the minute, so a To on a whole minute runs
  # through the end of that minute. One given to the second runs through the
  # end of that second.
  defp list_option(%{field: :to, operator: :lte, value: value}) do
    with {:ok, time} <- parse_time(value) do
      padding_usec = if time.second == 0, do: 59_999_999, else: 999_999
      {:ok, {:until, DateTime.add(time, padding_usec, :microsecond)}}
    end
  end

  defp list_option(_filter), do: :error

  # PostgreSQL text cannot hold U+0000, so no entry can match such a value.
  defp text_option(key, value) when is_binary(value) and value != "" do
    if String.contains?(value, <<0>>), do: :error, else: {:ok, {key, value}}
  end

  defp text_option(_key, _value), do: :error

  # A time is UTC: written with `Z` or with no zone, as the bar writes it.
  # Another offset is refused, because the bar would show it as a different
  # time than the one filtered by. Years before 1 cannot be stored.
  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, 0} ->
        storable_time(time)

      {:ok, _time, _offset} ->
        :error

      {:error, _reason} ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, naive} -> naive |> DateTime.from_naive!("Etc/UTC") |> storable_time()
          {:error, _reason} -> :error
        end
    end
  end

  defp parse_time(_value), do: :error

  # Whole seconds at microsecond precision, to match the stored column.
  defp storable_time(%DateTime{year: year} = time) when year >= 1,
    do: {:ok, %{time | microsecond: {0, 6}}}

  defp storable_time(_time), do: :error

  ## Rendering

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Debug log"
      active={:debug_log}
    >
      <p class="text-sm text-muted">
        Telemetry events this installation chose to keep. Times are UTC.
      </p>

      <.notice :if={not @capture_enabled?} id="capture-off-notice" kind="warning">
        Capture is off. Entries stored earlier are still shown.
      </.notice>

      <div id="debug-log-filters" class="flex flex-wrap items-center gap-2">
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>

      <.table id="debug-log-entries" rows={@streams.entries}>
        <:col :let={{_id, entry}} label="Time (UTC)">
          <.link
            navigate={~p"/admin/debug-log/#{entry.id}"}
            class="ui-link whitespace-nowrap font-mono text-xs tabular-nums"
          >
            {format_time(entry.occurred_at)}
          </.link>
        </:col>
        <:col :let={{_id, entry}} label="Level"><.level level={entry.level} /></:col>
        <:col :let={{_id, entry}} label="Event">
          <span class="block max-w-xs truncate font-mono text-xs" title={entry.event}>
            {entry.event}
          </span>
        </:col>
        <:col :let={{_id, entry}} label="Account">
          <span data-role="account" class="block max-w-[12rem] truncate" title={entry.account}>
            {entry.account || "—"}
          </span>
        </:col>
        <:col :let={{_id, entry}} label="Correlation">
          <span
            class="block max-w-[10rem] truncate font-mono text-xs text-muted"
            title={entry.correlation_id}
          >
            {entry.correlation_id || "—"}
          </span>
        </:col>
      </.table>

      <.empty_state :if={@empty?} id="debug-log-empty" icon="hero-inbox" title="No entries match">
        Change or clear the filters to see more entries.
      </.empty_state>

      <div :if={@cursor} class="flex justify-center">
        <.button id="load-more" variant="outline" phx-click="load-more" phx-disable-with="Loading...">
          Load more
        </.button>
      </div>
    </Layouts.admin>
    """
  end

  attr :level, :string, required: true

  @doc """
  A badge for an entry's level; errors stand out.
  """
  def level(assigns) do
    ~H"""
    <.status_badge kind={if @level == "error", do: "error", else: "neutral"}>{@level}</.status_badge>
    """
  end

  @doc """
  Formats an entry time to the second. Entry times are stored in UTC.
  """
  def format_time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S")
end
