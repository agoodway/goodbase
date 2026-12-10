defmodule GoodBase.IssuesWeb.Admin.ErrorsLive.Index do
  @moduledoc """
  Grouped local errors captured by `GoodBase.Issues`, newest occurrence first,
  for superadmins.

  Filters are driven by `LiveFilter` in the URL query string (`status`,
  `source`, `kind`, `muted`, `search`, `from`, `to`).
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Issues
  alias GoodBase.Issues.{Config, Error}

  @page_size 50
  @statuses Error.statuses()
  @sources Error.sources()

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Errors",
       local_enabled?: Config.local_enabled?(),
       cloud_configured?: Config.cloud_configured?(),
       applied_default_status?: false,
       visible_count: 0
     )
     |> stream_configure(:errors, dom_id: &"error-#{&1.id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    strings = string_params(params)

    effective_params =
      if not socket.assigns.applied_default_status? and strings == %{} do
        %{"status" => "eq.unresolved"}
      else
        strings
      end

    config = filter_config(effective_params)
    {parsed, _other_params} = LiveFilter.from_params(effective_params, config)
    filters = offered_filters(parsed)

    {:noreply,
     socket
     |> assign(applied_default_status?: true)
     |> LiveFilter.init(config, filters)
     |> assign(list_options: list_options(filters))
     |> load_page(nil)}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: ~p"/admin/errors?#{params}")}
  end

  @impl true
  def handle_event("load-more", _params, socket) do
    {:noreply, load_page(socket, socket.assigns.cursor)}
  end

  @impl true
  def handle_event("toggle-status", %{"id" => id}, socket) do
    with {:ok, error} <- Issues.get_error(id),
         {:ok, updated} <- flip_status(error) do
      {:noreply, apply_row_update(socket, updated)}
    else
      _other -> {:noreply, put_flash(socket, :error, "Could not update error status.")}
    end
  end

  @impl true
  def handle_event("toggle-mute", %{"id" => id}, socket) do
    with {:ok, error} <- Issues.get_error(id),
         {:ok, updated} <- Issues.set_muted(error, not error.muted) do
      {:noreply, apply_row_update(socket, updated)}
    else
      _other -> {:noreply, put_flash(socket, :error, "Could not update mute state.")}
    end
  end

  defp flip_status(%Error{status: "resolved"} = error), do: Issues.reopen_error(error)
  defp flip_status(%Error{} = error), do: Issues.resolve_error(error)

  defp apply_row_update(socket, updated) do
    filtered_status = Keyword.get(socket.assigns.list_options, :status)
    filtered_muted = Keyword.get(socket.assigns.list_options, :muted)

    status_mismatch? = not is_nil(filtered_status) and filtered_status != updated.status
    muted_mismatch? = not is_nil(filtered_muted) and filtered_muted != updated.muted

    if status_mismatch? or muted_mismatch? do
      visible_count = max(socket.assigns.visible_count - 1, 0)

      socket
      |> assign(
        visible_count: visible_count,
        empty?: visible_count == 0 and is_nil(socket.assigns.cursor)
      )
      |> stream_delete(:errors, updated)
    else
      stream_insert(socket, :errors, updated)
    end
  end

  defp load_page(socket, cursor) do
    errors =
      Issues.list_errors(socket.assigns.list_options ++ [before: cursor, limit: @page_size])

    next_cursor =
      case List.last(errors) do
        last when length(errors) == @page_size -> {last.last_occurrence_at, last.id}
        _short_page -> nil
      end

    visible_count =
      if cursor, do: socket.assigns.visible_count + length(errors), else: length(errors)

    socket
    |> assign(cursor: next_cursor, visible_count: visible_count)
    |> assign(empty?: visible_count == 0 and is_nil(next_cursor))
    |> stream(:errors, errors, reset: is_nil(cursor))
  end

  defp filter_config(params) do
    [
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        options: @statuses,
        always_on: true
      ),
      LiveFilter.select(:source,
        label: "Source",
        operators: [:eq],
        options: @sources,
        always_on: true
      ),
      LiveFilter.select(:kind,
        label: "Kind",
        operators: [:eq],
        options: kind_options(params["kind"])
      ),
      LiveFilter.select(:muted,
        label: "Muted",
        operators: [:eq],
        options: ["true", "false"]
      ),
      LiveFilter.text(:search,
        label: "Search",
        operators: [:ilike],
        default_operator: :ilike,
        mode: :command
      ),
      LiveFilter.datetime(:from,
        label: "From (UTC)",
        operators: [:gte],
        default_operator: :gte,
        query_field: :last_occurrence_at,
        time_format: :twenty_four_hour
      ),
      LiveFilter.datetime(:to,
        label: "To (UTC)",
        operators: [:lte],
        default_operator: :lte,
        query_field: :last_occurrence_at,
        time_format: :twenty_four_hour
      )
    ]
  end

  defp kind_options("eq." <> kind) when kind != "" do
    if String.valid?(kind) and not String.contains?(kind, <<0>>),
      do: Enum.sort(Enum.uniq([kind | Issues.kinds()])),
      else: Issues.kinds()
  end

  defp kind_options(_param), do: Issues.kinds()

  defp string_params(params), do: Map.filter(params, fn {_key, value} -> is_binary(value) end)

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

  defp list_option(%{field: :status, operator: :eq, value: value}) when value in @statuses,
    do: {:ok, {:status, value}}

  defp list_option(%{field: :source, operator: :eq, value: value}) when value in @sources,
    do: {:ok, {:source, value}}

  defp list_option(%{field: :muted, operator: :eq, value: "true"}), do: {:ok, {:muted, true}}
  defp list_option(%{field: :muted, operator: :eq, value: "false"}), do: {:ok, {:muted, false}}

  defp list_option(%{field: :kind, operator: :eq, value: value}),
    do: safe_text_option(:kind, value)

  defp list_option(%{field: :search, operator: :ilike, value: value}),
    do: safe_text_option(:search, value)

  defp list_option(%{field: :from, operator: :gte, value: value}) do
    with {:ok, time} <- parse_utc_time(value), do: {:ok, {:since, time}}
  end

  defp list_option(%{field: :to, operator: :lte, value: value}) do
    with {:ok, time} <- parse_utc_time(value) do
      padding_usec = if time.second == 0, do: 59_999_999, else: 999_999
      {:ok, {:until, DateTime.add(time, padding_usec, :microsecond)}}
    end
  end

  defp list_option(_filter), do: :error

  defp safe_text_option(key, value) when is_binary(value) and value != "" do
    if String.contains?(value, <<0>>), do: :error, else: {:ok, {key, value}}
  end

  defp safe_text_option(_key, _value), do: :error

  defp parse_utc_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, %DateTime{year: year} = time, 0} when year >= 1 ->
        {:ok, %{time | microsecond: {0, 6}}}

      {:ok, _time, _offset} ->
        :error

      {:error, _reason} ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, %NaiveDateTime{year: year} = naive} when year >= 1 ->
            {:ok, %{DateTime.from_naive!(naive, "Etc/UTC") | microsecond: {0, 6}}}

          _invalid ->
            :error
        end
    end
  end

  defp parse_utc_time(_other), do: :error

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Errors"
      active={:errors}
    >
      <:actions>
        <.status_badge
          id="cloud-status-badge"
          kind={if @cloud_configured?, do: "primary", else: "neutral"}
          dot
        >
          {if @cloud_configured?, do: "Cloud forwarding on", else: "Local only"}
        </.status_badge>
      </:actions>

      <p class="text-sm text-muted">
        Server and browser exceptions grouped by fingerprint. Times are UTC.
      </p>

      <.notice :if={not @local_enabled?} id="local-capture-off-notice" kind="warning">
        Local capture is off. Errors stored earlier are still shown.
      </.notice>

      <div id="issues-errors-filters" class="flex flex-wrap items-center gap-2">
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>

      <.table id="issues-errors-table" rows={@streams.errors}>
        <:col :let={{_id, error}} label="Error">
          <div class="min-w-0 space-y-0.5">
            <div class="flex flex-wrap items-center gap-2">
              <.link
                navigate={~p"/admin/errors/#{error.id}"}
                class="ui-link font-mono text-xs font-semibold"
              >
                {error.kind}
              </.link>
              <.tag>{source_label(error.source)}</.tag>
              <.tag :if={error.muted}>Muted</.tag>
            </div>
            <p class="max-w-md truncate text-xs text-muted" title={error.reason}>
              {error.reason}
            </p>
          </div>
        </:col>
        <:col :let={{_id, error}} label="Location">
          <div class="min-w-0 font-mono text-xs">
            <p class="max-w-[14rem] truncate" title={error.source_function}>
              {error.source_function}
            </p>
            <p class="max-w-[14rem] truncate text-muted" title={error.source_line}>
              {error.source_line}
            </p>
          </div>
        </:col>
        <:col :let={{_id, error}} label="Status">
          <.error_status_badge status={error.status} />
        </:col>
        <:col :let={{_id, error}} label="Events">
          <span class="font-mono text-xs tabular-nums">{error.occurrence_count}</span>
        </:col>
        <:col :let={{_id, error}} label="Last seen (UTC)">
          <span class="whitespace-nowrap font-mono text-xs tabular-nums text-muted">
            {format_time(error.last_occurrence_at)}
          </span>
        </:col>
        <:action :let={{_id, error}}>
          <div class="flex items-center gap-1">
            <.button
              id={"toggle-status-#{error.id}"}
              type="button"
              variant="ghost"
              size="sm"
              phx-click="toggle-status"
              phx-value-id={error.id}
              aria-label={"#{action_label(error.status)} #{error.kind}"}
            >
              {action_label(error.status)}
            </.button>
            <.button
              id={"toggle-mute-#{error.id}"}
              type="button"
              variant="ghost"
              size="sm"
              phx-click="toggle-mute"
              phx-value-id={error.id}
              aria-label={"#{mute_label(error.muted)} #{error.kind}"}
            >
              {mute_label(error.muted)}
            </.button>
          </div>
        </:action>
      </.table>

      <.empty_state
        :if={@empty?}
        id="issues-errors-empty"
        icon="hero-check-circle"
        title="No errors match"
      >
        No captured errors match the current filters.
      </.empty_state>

      <.load_more :if={@cursor} id="issues-load-more" phx-click="load-more" />
    </Layouts.admin>
    """
  end

  attr :status, :string, required: true

  @doc "Renders a status badge for a grouped error."
  def error_status_badge(assigns) do
    ~H"""
    <.status_badge kind={if @status == "unresolved", do: "error", else: "neutral"} dot>
      {if @status == "unresolved", do: "Unresolved", else: "Resolved"}
    </.status_badge>
    """
  end

  @doc "Formats a UTC error timestamp to the second."
  @spec format_time(DateTime.t()) :: String.t()
  def format_time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S")

  @doc "Formats an error source string in sentence case."
  @spec source_label(String.t()) :: String.t()
  def source_label("browser"), do: "Browser"
  def source_label(_other), do: "Server"

  defp action_label("resolved"), do: "Reopen"
  defp action_label(_other), do: "Resolve"

  defp mute_label(true), do: "Unmute"
  defp mute_label(_other), do: "Mute"
end
