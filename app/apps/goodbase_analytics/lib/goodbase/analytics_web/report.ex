defmodule GoodBase.AnalyticsWeb.Report do
  @moduledoc """
  The analytics report for one workspace: headline numbers, a chart of
  visitors, page views or custom events per day, and where visitors come
  from, what they use, where they land and which custom events they send.

  Pages render it for the workspace they show, the app's or an account's:

      <.live_component
        module={GoodBase.AnalyticsWeb.Report}
        id="analytics-report"
        workspace_id={GoodBase.Analytics.app_workspace_id()}
      />

  `sections` names what to show beside the headline counts and the chart
  (default: all):

    * `:engagement` - engaged sessions and average session length, which
      need the browser's engagement pings
    * `:sources`, `:entry_pages`, `:devices`, `:countries`, `:events` - the
      ranked lists

  The person picks the range and the chart's metric in the component. The
  data loads in the background, so the page renders at once, and loads again
  only when `workspace_id` or `sections` change. Days are UTC days, as every
  time in the app is shown in UTC.
  """
  use GoodBaseWeb, :live_component

  alias GoodAnalytics.Core.{Analytics, Audience}
  alias GoodAnalytics.Sources

  @ranges [{"7d", "7 days", 7}, {"30d", "30 days", 30}, {"90d", "90 days", 90}]
  # The key, the button's label and the chart's name.
  @metrics [
    {"visitors", "Visitors", "Visitors"},
    {"pageviews", "Page views", "Page views"},
    {"events", "Events", "Custom events"}
  ]
  @top 8
  @day %{key: :day, label: "1d", seconds: 86_400}
  @week %{key: :week, label: "1w", seconds: 7 * 86_400}

  @impl true
  def mount(socket) do
    {:ok, assign(socket, range: "30d", metric: "visitors")}
  end

  @sections [:engagement, :sources, :entry_pages, :devices, :countries, :events]

  @impl true
  def update(assigns, socket) do
    before = Map.take(socket.assigns, [:workspace_id, :sections])
    socket = socket |> assign(:sections, @sections) |> assign(assigns)

    if Map.take(socket.assigns, [:workspace_id, :sections]) == before do
      {:ok, socket}
    else
      {:ok, socket |> load_report() |> load_chart()}
    end
  end

  @impl true
  def handle_event("range", %{"range" => range}, socket) do
    if List.keymember?(@ranges, range, 0) do
      {:noreply, socket |> assign(:range, range) |> load_report() |> load_chart()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("metric", %{"metric" => metric}, socket) do
    if List.keymember?(@metrics, metric, 0) do
      {:noreply, socket |> assign(:metric, metric) |> load_chart()}
    else
      {:noreply, socket}
    end
  end

  defp load_report(socket) do
    %{workspace_id: workspace_id, range: range, sections: sections} = socket.assigns

    assign_async(socket, :report, fn ->
      {:ok, %{report: report(workspace_id, window(range), sections)}}
    end)
  end

  defp load_chart(socket) do
    %{workspace_id: workspace_id, range: range, metric: metric} = socket.assigns

    assign_async(socket, :chart, fn ->
      {:ok, %{chart: chart(workspace_id, range, metric)}}
    end)
  end

  # Queries only the lists that are shown.
  defp report(workspace_id, window, sections) do
    opts = [window: window]

    for section <- sections,
        section != :engagement,
        into: %{kpis: Analytics.kpis(workspace_id, opts)} do
      {section, list(section, workspace_id, opts)}
    end
  end

  defp list(:sources, workspace_id, opts),
    do: breakdown(workspace_id, :source_platform, :users, opts, &source_label/1)

  defp list(:devices, workspace_id, opts),
    do:
      breakdown(
        workspace_id,
        :device_type,
        :users,
        opts,
        &(&1 |> other_label() |> String.capitalize())
      )

  defp list(:countries, workspace_id, opts),
    do: breakdown(workspace_id, :country, :users, opts, &other_label/1)

  defp list(:events, workspace_id, opts),
    do:
      breakdown(
        workspace_id,
        :event_name,
        :events,
        opts ++ [filters: [event_type: "custom"]],
        & &1
      )

  defp list(:entry_pages, workspace_id, opts) do
    Analytics.session_metrics(workspace_id, opts).entry_pages
    |> Enum.sort_by(fn {path, count} -> {-count, path} end)
    |> Enum.take(@top)
    |> Enum.map(fn {path, count} -> %{label: path, value: count} end)
  end

  defp breakdown(workspace_id, dimension, metric, opts, label) do
    workspace_id
    |> Audience.breakdown(dimension, opts ++ [metrics: [metric], limit: @top])
    |> Enum.map(&%{label: label.(&1.value), value: Map.fetch!(&1, metric)})
  end

  defp chart(workspace_id, range, metric) do
    window = window(range)
    interval = if weekly?(range), do: @week, else: @day

    {metric, filters} =
      case metric do
        "visitors" -> {:visitors, []}
        "pageviews" -> {:pageviews, []}
        "events" -> {:events, [{:event_type, "custom"}]}
      end

    workspace_id
    |> Analytics.timeseries(metric,
      window: window,
      bucket_interval: interval,
      filters: filters
    )
    |> Enum.map(
      &%{label: &1.bucket_start |> DateTime.to_date() |> Date.to_iso8601(), value: &1.value}
    )
  end

  # Whole UTC days, ending with today.
  defp window(range) do
    {_key, _label, days} = List.keyfind(@ranges, range, 0)
    end_at = DateTime.new!(Date.add(Date.utc_today(), 1), ~T[00:00:00])
    %{start_at: DateTime.add(end_at, -days * 86_400), end_at: end_at}
  end

  # Ninety daily bars are too thin to read on a phone.
  defp weekly?(range), do: range == "90d"

  @not_set GoodAnalytics.SQL.not_set()

  # Server-recorded events have no source, unlike a direct visit ("direct").
  defp source_label(@not_set), do: "Unknown"
  defp source_label(platform), do: Sources.platform_name(platform)

  defp other_label(@not_set), do: "Unknown"
  defp other_label(value), do: value

  defp percent(rate), do: "#{round(rate * 100)}%"

  defp duration(seconds) do
    seconds = round(seconds)
    if seconds < 60, do: "#{seconds}s", else: "#{div(seconds, 60)}m #{rem(seconds, 60)}s"
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        ranges: @ranges,
        metrics: @metrics,
        range_label: @ranges |> List.keyfind(assigns.range, 0) |> elem(1),
        chart_label:
          "#{@metrics |> List.keyfind(assigns.metric, 0) |> elem(2)} per " <>
            if(weekly?(assigns.range), do: "week", else: "day")
      )

    ~H"""
    <section id={@id} class="space-y-6" aria-label="Analytics report">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <p class="text-sm text-muted">Last {@range_label}, in UTC days.</p>
        <.button_group id={"#{@id}-range"} label="Range">
          <.button
            :for={{key, label, _days} <- @ranges}
            id={"#{@id}-range-#{key}"}
            variant={if @range == key, do: "soft", else: "outline"}
            size="sm"
            aria-pressed={to_string(@range == key)}
            phx-click="range"
            phx-value-range={key}
            phx-target={@myself}
          >
            {label}
          </.button>
        </.button_group>
      </div>

      <.async_result :let={report} assign={@report}>
        <:loading>
          <.skeleton shape="block" class="h-20 w-full" />
        </:loading>
        <:failed>
          <.notice kind="error">The report could not be loaded. Reload the page to try again.</.notice>
        </:failed>
        <.stats>
          <:stat label="Visitors" description={"#{format_number(report.kpis.new_visitors)} new"}>
            {format_number(report.kpis.visitors)}
          </:stat>
          <:stat label="Page views">{format_number(report.kpis.pageviews)}</:stat>
          <:stat label="Sessions">{format_number(report.kpis.sessions)}</:stat>
          <:stat :if={:engagement in @sections} label="Engaged sessions">
            {percent(report.kpis.engaged_rate)}
          </:stat>
          <:stat label="Bounce rate">{percent(report.kpis.bounce_rate)}</:stat>
          <:stat :if={:engagement in @sections} label="Avg. session">
            {duration(report.kpis.avg_duration)}
          </:stat>
        </.stats>
      </.async_result>

      <.panel id={"#{@id}-trend"} title="Over time" icon="hero-chart-bar">
          <.button_group id={"#{@id}-metric"} label="Chart" class="mb-4">
            <.button
              :for={{key, label, _name} <- @metrics}
              id={"#{@id}-metric-#{key}"}
              variant={if @metric == key, do: "soft", else: "outline"}
              size="sm"
              aria-pressed={to_string(@metric == key)}
              phx-click="metric"
              phx-value-metric={key}
              phx-target={@myself}
            >
              {label}
            </.button>
          </.button_group>
        <.async_result :let={points} assign={@chart}>
          <:loading><.skeleton shape="block" class="h-40 w-full" /></:loading>
          <:failed>
            <.notice kind="error">The chart could not be loaded. Reload the page to try again.</.notice>
          </:failed>
          <.bar_chart
            id={"#{@id}-chart"}
            label={@chart_label}
            points={points}
          />
        </.async_result>
      </.panel>

      <div class="grid gap-6 lg:grid-cols-2">
        <.panel
          :for={{key, title, icon, label, value_label} <- lists(@sections)}
          id={"#{@id}-#{key}"}
          title={title}
          icon={icon}
        >
          <.async_result :let={report} assign={@report}>
            <:loading>
              <div class="space-y-2">
                <.skeleton :for={_ <- 1..4} class="w-full" />
              </div>
            </:loading>
            <:failed>
              <p class="text-sm text-muted">Not available.</p>
            </:failed>
            <.bar_list
              id={"#{@id}-#{key}-list"}
              label={label}
              value_label={value_label}
              rows={Map.fetch!(report, key)}
            />
          </.async_result>
        </.panel>
      </div>
    </section>
    """
  end

  defp lists(sections) do
    for {key, _title, _icon, _label, _value_label} = list <- [
          {:sources, "Sources", "hero-arrow-down-on-square", "Source", "Visitors"},
          {:entry_pages, "Entry pages", "hero-document-text", "Page", "Sessions"},
          {:devices, "Devices", "hero-device-phone-mobile", "Device", "Visitors"},
          {:countries, "Countries", "hero-globe-alt", "Country", "Visitors"},
          {:events, "Custom events", "hero-bolt", "Event", "Events"}
        ],
        key in sections,
        do: list
  end
end
