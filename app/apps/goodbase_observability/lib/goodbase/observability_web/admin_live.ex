defmodule GoodBase.ObservabilityWeb.AdminLive do
  @moduledoc "Superadmin view of the settled minutes of one observed operation."
  use GoodBaseWeb, :live_view

  alias GoodBase.{Features, Instrumentation}
  alias GoodBase.Observability
  alias GoodBase.Observability.{Comparison, Summary}

  @modes [
    {"One build", "single"},
    {"Concurrent", "concurrent"},
    {"Before / after", "before_after"}
  ]
  @fields ~w(operation mode build other minutes at)
  @page_size 20

  @impl true
  def mount(_, _, socket) do
    socket =
      if connected?(socket) do
        schedule_check()
        attach_hook(socket, :report, :after_render, &start_report/1)
      else
        socket
      end

    {:ok,
     assign(socket, page_title: "Observability", modes: @modes, operations: operation_options())}
  end

  # PluginMount revalidates the user and installation on every message, even
  # while the page is idle. Checking access need not run another report.
  defp schedule_check, do: Process.send_after(self(), :check_access, 15_000)

  @impl true
  def handle_info(:check_access, socket) do
    schedule_check()
    {:noreply, socket}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_params(params, _, socket) do
    {:noreply, load(socket, Map.take(params, @fields))}
  end

  @impl true
  def handle_event("apply", %{"report" => fields}, socket) when is_map(fields) do
    params = Map.take(fields, @fields)

    if valid_fields?(params) and map_size(params) == length(@fields) do
      {:noreply, push_patch(socket, to: "/admin/observability?" <> URI.encode_query(params))}
    else
      {:noreply, invalid(socket)}
    end
  end

  def handle_event("apply", _, socket), do: {:noreply, invalid(socket)}
  def handle_event("refresh", _, socket), do: {:noreply, load(socket, socket.assigns.fields)}

  def handle_event("page", %{"table" => table, "step" => step}, socket)
      when table in ["points", "gaps"] and step in ["next", "previous"] do
    report = socket.assigns.report

    if report && report.reports do
      rows = if table == "points", do: report.points, else: report.gaps
      page = socket.assigns.pages[table] + if(step == "next", do: 1, else: -1)
      page = max(1, min(page, pages(rows)))
      {:noreply, update(socket, :pages, &Map.put(&1, table, page))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("page", _, socket), do: {:noreply, socket}

  defp valid_fields?(params) do
    Enum.all?(params, fn {_, value} -> is_binary(value) and byte_size(value) <= 128 end)
  end

  defp load(socket, params) do
    defaults = %{
      "operation" => default_operation(),
      "mode" => "single",
      "build" => Instrumentation.build_id(),
      "other" => "",
      "minutes" => "60",
      "at" => ""
    }

    if params && valid_fields?(params) do
      fields = Map.merge(defaults, params)

      socket
      |> cancel_async(:report)
      |> assign(
        pending: true,
        fields: fields,
        form: to_form(fields, as: :report),
        report: nil,
        error: nil,
        pages: %{"points" => 1, "gaps" => 1}
      )
    else
      socket |> assign(form: to_form(defaults, as: :report)) |> invalid()
    end
  end

  defp invalid(socket) do
    socket
    |> cancel_async(:report)
    |> assign(pending: false, fields: nil, report: nil, error: :invalid_options)
  end

  # Finish the admin layout's database reads before the report's non-queuing checkout.
  defp start_report(%{assigns: %{pending: true, fields: fields, current_scope: scope}} = socket) do
    socket |> assign(:pending, false) |> start_async(:report, fn -> query(scope, fields) end)
  end

  defp start_report(socket), do: socket

  # start_async runs only when connected. PluginMount checks access again before
  # handle_async, and LiveView drops superseded task refs for the same name.
  @impl true
  def handle_async(:report, _, %{assigns: %{fields: nil}} = socket), do: {:noreply, socket}

  def handle_async(:report, {:ok, {:ok, report}}, socket),
    do: {:noreply, assign(socket, report: report)}

  def handle_async(:report, {:ok, {:error, :unauthorized}}, socket),
    do: {:noreply, redirect(socket, to: "/dashboard")}

  def handle_async(:report, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, error: reason)}

  def handle_async(:report, {:exit, _}, socket),
    do: {:noreply, assign(socket, error: :unavailable)}

  defp query(scope, fields) do
    with {:ok, operation} <- operation(fields["operation"]),
         true <- Regex.match?(~r/\A[0-9]{1,5}\z/, fields["minutes"]),
         {minutes, ""} when minutes in 1..10_080 <- Integer.parse(fields["minutes"]),
         true <-
           fields["other"] == "" or Regex.match?(~r/\A[A-Za-z0-9_.:@+-]+\z/, fields["other"]),
         {:ok, at} <- boundary(fields["at"]) do
      roster = Application.get_env(:goodbase_observability, Observability, [])[:expected_nodes]

      opts = [
        operation: operation,
        start: DateTime.add(at, -minutes, :minute),
        end: at,
        expected_nodes: roster
      ]

      builds = [fields["build"], fields["other"]]

      case fields["mode"] do
        "single" ->
          Observability.summary(scope, [builds: [fields["build"]]] ++ opts)

        "concurrent" ->
          Comparison.run(scope, [mode: :concurrent, builds: builds] ++ opts)

        "before_after" when minutes <= 5040 ->
          Comparison.run(
            scope,
            Keyword.merge(opts,
              mode: :before_after,
              builds: builds,
              boundary: at,
              end: DateTime.add(at, minutes, :minute)
            )
          )

        _ ->
          {:error, :invalid_options}
      end
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp boundary(""), do: {:ok, Summary.settled()}

  defp boundary(value) do
    with true <- byte_size(value) == 16,
         {:ok, dt, 0} when dt.year in 1970..9998 <- DateTime.from_iso8601(value <> ":00Z"),
         do: {:ok, dt}
  end

  # Every operation a unit names, as `name:revision`. History stays readable
  # after an operation stops being observed.
  defp operation_options do
    observed = Features.catalog().observed

    for {name, revision} = key <- Summary.operations() do
      label = if revision == 1, do: name, else: "#{name} revision #{revision}"
      label = if Map.has_key?(observed, key), do: label, else: label <> " (not observed)"
      {label, "#{name}:#{revision}"}
    end
  end

  defp default_operation do
    observed = Features.catalog().observed
    operations = Summary.operations()

    case Enum.find(operations, &Map.has_key?(observed, &1)) || List.first(operations) do
      {name, revision} -> "#{name}:#{revision}"
      nil -> ""
    end
  end

  defp operation(value) do
    with [name, revision] <- String.split(value, ":"),
         {revision, ""} <- Integer.parse(revision),
         do: {:ok, {name, revision}}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      active={:observability}
      title="Observability"
    >
      <:actions>
        <.button
          id="refresh-report"
          variant="outline"
          icon="hero-arrow-path"
          phx-click="refresh"
          disabled={is_nil(@fields) || (!@error && !@report)}
        >Refresh</.button>
      </:actions>
      <div class="space-y-6" id="operation-report">
        <.form for={@form} id="report-options" phx-submit="apply" class="space-y-2">
          <div class="grid items-end gap-x-3 sm:grid-cols-3 lg:grid-cols-[1.5fr_1fr_1fr_1fr_1fr_15rem_auto]">
            <.input
              field={@form[:operation]}
              type="select"
              label="Operation"
              options={@operations}
              prompt={if @operations == [], do: "No unit names an operation"}
            />
            <.input field={@form[:mode]} type="select" label="View" options={@modes} />
            <.input field={@form[:build]} label="Build" maxlength="128" required />
            <.input
              field={@form[:other]}
              label="Compare with"
              placeholder="Second build"
              maxlength="128"
            />
            <.input
              field={@form[:minutes]}
              label="Minutes per window"
              type="number"
              min="1"
              max="10080"
              required
            />
            <.input field={@form[:at]} label="End or rollout (UTC)" type="datetime-local" />
            <.button type="submit" class="mb-4">Apply</.button>
          </div>
          <p class="text-sm text-muted">
            Leave the end blank for the latest settled minute, one minute after it closes. Before / after uses equal windows around a manually selected rollout.
          </p>
          <p class="text-sm text-muted">
            To see when a unit's failures began and on which build, and whether its tests pass, open it in <.link
              id="units-link"
              navigate="/admin/units"
              class="link"
            >Units</.link>.
          </p>
        </.form>
        <div id="report-status" role="status" aria-atomic="true">
          <.notice :if={@error} id="report-error" kind="warning">{error_text(@error)}</.notice>
          <span :if={!@error && !@report}><.spinner /> Loading report…</span>
          <div :if={@report} id="report-health" class="flex flex-wrap items-center gap-3 text-sm">
            <span class="sr-only">{if @report.reports,
              do: "Report loaded.",
              else: "History unavailable."}</span>
            <.status_badge dot kind={if @report.service == :ready, do: "primary", else: "neutral"}>
              Service: {@report.service}
            </.status_badge>
            <.status_badge>Coverage: {@report.coverage}</.status_badge>
            <span class="text-muted">Last heartbeat: {utc(@report.last_heartbeat)}</span>
          </div>
        </div>
        <.results :if={@report} report={@report} pages={@pages} />
      </div>
    </Layouts.admin>
    """
  end

  defp results(assigns) do
    ~H"""
    <.notice :if={!@report.reports} kind="warning">
      History is unavailable. Check the storage configuration and migration status before refreshing.
    </.notice>
    <div :if={@report.reports} class="space-y-5">
      <.panel title="Observed calls" id="observations">
        <p class="text-sm text-muted">
          {utc(@report.start)} to {utc(@report.end)} (exclusive). Every call to
          <code class="font-mono">{elem(@report.operation, 0)}</code>
          revision {elem(@report.operation, 1)}, from any caller.
        </p>
        <p :if={@report[:boundary]} class="mt-2 text-sm">
          Manual rollout: {utc(@report.boundary)}. Per side: {@report.comparison.minutes} matched minutes, {DateTime.diff(
            @report.boundary,
            @report.start,
            :minute
          ) - @report.comparison.minutes} excluded.
          The comparison pairs minutes equally far from rollout and excludes mixed or partial transition minutes. Build totals cover the full range.
        </p>
        <p :if={@report.coverage != :complete} class="mt-2 text-sm">
          {coverage_text(@report.coverage)}
        </p>
        <.comparison :if={@report[:comparison]} comparison={@report.comparison} />
        <div class="mt-4 grid gap-6 md:grid-cols-2">
          <.observations
            :for={{build, index} <- Enum.with_index(@report.builds, 1)}
            index={index}
            build={build}
            data={@report.reports[build]}
            report={@report}
          />
        </div>
        <.accordion id="report-details" class="mt-4">
          <:item title="Attempts and coverage by interval">
            <p :for={{build, index} <- Enum.with_index(@report.builds, 1)} class="mb-2 break-all">
              Build {index}: <span class="font-mono">{build}</span>
            </p>
            <.pager table="points" rows={@report.points} page={@pages["points"]} />
            <.table id="report-points" rows={page_rows(@report.points, @pages["points"])}>
              <:col :let={point} label="Start" class="font-mono">{utc(point.start)}</:col>
              <:col :let={point} label="End (exclusive)" class="font-mono">{utc(point.end)}</:col>
              <:col
                :let={point}
                :for={{build, index} <- Enum.with_index(@report.builds, 1)}
                label={"Build #{index} attempts"}
              >
                {attempts(point.reports[build])}
              </:col>
              <:col :let={point} label="Coverage">
                {Phoenix.Naming.humanize(point.coverage)}{if point.reasons != [],
                  do: ": " <> reasons(point)}
              </:col>
            </.table>
          </:item>
          <:item :if={@report.gaps != []} title={"Coverage gaps (#{length(@report.gaps)})"}>
            <.pager table="gaps" rows={@report.gaps} page={@pages["gaps"]} />
            <.table id="report-gaps" rows={page_rows(@report.gaps, @pages["gaps"])}>
              <:col :let={gap} label="Start" class="font-mono">{utc(gap.start)}</:col>
              <:col :let={gap} label="End (exclusive)" class="font-mono">{utc(gap.end)}</:col>
              <:col :let={gap} label="Reasons">{reasons(gap)}</:col>
            </.table>
          </:item>
        </.accordion>
      </.panel>
      <.storage :if={@report.retention} health={@report.retention} />
    </div>
    """
  end

  defp pages(rows), do: div(length(rows) + @page_size - 1, @page_size)
  defp page_rows(rows, page), do: Enum.slice(rows, (page - 1) * @page_size, @page_size)

  defp pager(assigns) do
    assigns = assign(assigns, :last, pages(assigns.rows))

    ~H"""
    <.button_group :if={@last > 1} label={"Page through #{@table}"} class="mb-2">
      <.button
        variant="outline"
        phx-click="page"
        phx-value-table={@table}
        phx-value-step="previous"
        disabled={@page == 1}
        aria-controls={"report-#{@table}"}
      >
        Previous
      </.button>
      <.button_group_text role="status">{@page} of {@last}</.button_group_text>
      <.button
        variant="outline"
        phx-click="page"
        phx-value-table={@table}
        phx-value-step="next"
        disabled={@page == @last}
        aria-controls={"report-#{@table}"}
      >
        Next
      </.button>
    </.button_group>
    """
  end

  defp reasons(row), do: Enum.map_join(row.reasons, ", ", &reason/1)

  defp observations(assigns) do
    data = assigns.data
    minutes = DateTime.diff(assigns.report.end, assigns.report.start, :minute)

    observed = data.attempts > 0 or data.minutes.recorded > 0

    assigns =
      assign(assigns,
        observed: observed,
        investigate: observed and investigate?(assigns.build),
        outcomes: ~w(success failed exception invalid rejected cancelled accepted unknown),
        expired: minutes - Enum.sum(Map.values(data.minutes))
      )

    ~H"""
    <section class={["min-w-0 space-y-4", length(@report.builds) == 1 && "md:col-span-2"]}>
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h3 class="break-all font-semibold">{@build}</h3>
        <.investigate :if={@investigate} index={@index} build={@build} report={@report} />
      </div>
      <p id={"minutes-#{@index}"} class="text-sm text-muted">
        Minutes: {@data.minutes.recorded} recorded · {@data.minutes.not_recorded} not recorded · {@data.minutes.no_collector} no collector<span :if={
          @expired > 0
        }> · {@expired} past retention</span>
      </p>
      <.notice :if={!@observed && @data.minutes.not_recorded > 0}>
        This build's collectors ran but did not record this operation. Check that a unit names it and that it is observed in this build.
      </.notice>
      <.notice :if={!@observed && @data.minutes.not_recorded == 0}>
        No collector of this build wrote anything in this window. Choose a different build or time range, or check that Observability runs.
      </.notice>
      <div :if={@observed} class="space-y-4">
        <.stats class={length(@report.builds) == 2 && "lg:grid-cols-2"}>
          <:stat label="Attempts" description={"#{@data.eligible} eligible"}>{@data.attempts}</:stat>
          <:stat label="Failure rate" description={"#{@data.failures} failed or raised"}>
            {rate(@data.failure_rate)}
          </:stat>
          <:stat
            label="Successful p95"
            description={"Timed successes: #{@data.success_latency.timed_count}"}
          >
            {bound(@data.success_latency.p95_us)}
          </:stat>
          <:stat label="Successful mean">{duration(@data.success_latency.mean_us)}</:stat>
        </.stats>
        <.activity :if={length(@report.points) > 1} report={@report} build={@build} />
        <.list>
          <:item title="All outcomes">
            {@data.all_latency.timed_count} timed, p95 {bound(@data.all_latency.p95_us)}, mean {duration(
              @data.all_latency.mean_us
            )}
          </:item>
          <:item :for={outcome <- @outcomes} title={String.capitalize(outcome)}>
            {Map.get(@data.by_outcome, outcome, 0)}
          </:item>
        </.list>
        <p class="text-sm text-muted">
          Failure rate includes only successes, failures and exceptions. Excluded: {@data.attempts -
            @data.eligible}.
        </p>
      </div>
    </section>
    """
  end

  # The operator sets this only when the destination serves operation examples.
  # The page never checks for Runtime itself.
  defp investigate?(build) do
    Application.get_env(:goodbase_observability, :runtime_examples, false) == true and
      build != "unknown" and byte_size(build) <= 128 and
      Regex.match?(~r/\A[A-Za-z0-9_.:@+-]+\z/, build)
  end

  defp investigate(assigns) do
    {from, to} = build_window(assigns.report, assigns.build)

    assigns =
      assign(assigns,
        from: from,
        to: to,
        filters: runtime_filters(assigns.report.operation, assigns.build, from, to)
      )

    ~H"""
    <.popover
      id={"runtime-handoff-#{@index}"}
      align="end"
      arrow={false}
      class="max-h-[calc(100dvh-1rem)] w-96 overflow-y-auto overscroll-contain"
      restore_focus
    >
      <:trigger size="sm" aria-label={"Investigate in Runtime: #{@build}"}>
        Investigate in Runtime
      </:trigger>
      <:title>Find examples</:title>
      <:description>{utc(@from)} to {utc(@to)} (exclusive)</:description>
      <div class="space-y-3">
        <p>
          Add these filters to <code class="font-mono">goodbase runtime operation-examples --production</code>.
        </p>
        <.code_block
          id={"runtime-filters-#{@index}"}
          class="code-block-wrap"
          title="Filters"
          copy={@filters}
          copy_label={"Copy Runtime filters for #{@build}"}
        >
          <:source>{@filters}</:source>
        </.code_block>
        <p>
          Then add <code class="font-mono">--env</code>
          and <code class="font-mono">--deployment</code>
          for the deployment you are investigating, and <code class="font-mono">--reason investigation</code>. Use an account authorized to read it.
        </p>
        <p class="text-muted">
          Runtime has examples only if its policy captures a unit that runs this operation. Examples may come from minutes the comparison did not match. They are not the exact samples behind the percentiles.
        </p>
      </div>
    </.popover>
    """
  end

  # A rollout comparison attributes each side of the boundary to one build.
  defp build_window(%{boundary: boundary, builds: [build, _]} = report, build),
    do: {report.start, boundary}

  defp build_window(%{boundary: boundary} = report, _), do: {boundary, report.end}
  defp build_window(report, _), do: {report.start, report.end}

  # Validated labels need no shell quoting. The CLI would read a separate value
  # that starts with "--" as another flag, so a leading dash uses "=".
  defp runtime_filters({name, revision}, build, from, to) do
    separator = if String.starts_with?(build, "-"), do: "=", else: " "

    "--operation #{name} --revision #{revision} --build#{separator}#{build} --from #{minute(from)} --to #{minute(to)}"
  end

  defp minute(time), do: Calendar.strftime(time, "%Y-%m-%dT%H:%M:00Z")

  # What a point shows when nothing counted: recorded minutes with no calls,
  # collectors that ran without recording it, or no collector at all.
  defp state(%{attempts: n}) when n > 0, do: :calls
  defp state(%{minutes: %{recorded: n}}) when n > 0, do: :idle
  defp state(%{minutes: %{not_recorded: n}}) when n > 0, do: :not_recorded
  defp state(_), do: :no_collector

  defp attempts(data) do
    case state(data) do
      :calls -> data.attempts
      :idle -> "No calls"
      :not_recorded -> "Not recorded"
      :no_collector -> "No collector"
    end
  end

  defp activity(assigns) do
    points =
      for p <- assigns.report.points do
        data = p.reports[assigns.build]
        %{time: p.start, count: data.attempts, state: state(data), coverage: p.coverage}
      end

    peak =
      for p <- assigns.report.points, {_, data} <- p.reports, reduce: 0 do
        max_count -> max(max_count, data.attempts)
      end

    assigns = assign(assigns, points: points, peak: peak)

    ~H"""
    <figure class="space-y-2 text-sm">
      <figcaption>
        Attempts per {@report.point_minutes} min · Scale: 0 to {@peak}
        <span class="text-muted">
          · Low line: no calls · Dashed top: not recorded · Shaded column: no collector
        </span>
      </figcaption>
      <div
        aria-hidden="true"
        class={["flex h-24 items-end border-b border-base-300", length(@points) < 120 && "gap-px"]}
      >
        <span
          :for={point <- @points}
          class="flex h-full min-w-0 flex-1 items-end justify-center"
          data-state={point.state}
          title={"#{utc(point.time)}: #{mark(point)} (#{point.coverage})"}
        >
          <span
            :if={point.state == :calls}
            class="w-full max-w-8 bg-primary"
            style={"height: #{point.count * 100 / max(@peak, 1)}%"}
          />
          <span :if={point.state == :idle} class="w-full max-w-8 border-t-2 border-base-content/60" />
          <span
            :if={point.state == :not_recorded}
            class="w-full max-w-8 self-start border-t-4 border-dashed border-base-content"
          />
          <span :if={point.state == :no_collector} class="h-full w-full max-w-8 bg-base-content/15" />
        </span>
      </div>
      <div class="flex justify-between text-xs text-muted">
        <span>{utc(@report.start)}</span><span>{utc(@report.end)}</span>
      </div>
    </figure>
    """
  end

  defp mark(%{state: :calls, count: count}), do: count
  defp mark(%{state: :idle}), do: "no calls"
  defp mark(%{state: :not_recorded}), do: "not recorded"
  defp mark(%{state: :no_collector}), do: "no collector"

  defp comparison(assigns) do
    ~H"""
    <.notice id="comparison" class="mt-4">
      <:title :if={@comparison.reason}>Comparison limited: {reason(@comparison.reason)}</:title>
      Matched minutes: {@comparison.minutes}.
      <span :if={@comparison.minutes > 0}>
        Eligible attempts: {@comparison.left.eligible} vs {@comparison.right.eligible}.
        Timed successes: {@comparison.left.success_latency.timed_count} vs {@comparison.right.success_latency.timed_count}.
      </span>
      <span :if={@comparison.failure_delta}>Failure rate change: {Float.round(
        @comparison.failure_delta * 100.0,
        2
      )} percentage points.</span>
      <span :if={@comparison.p95_delta_us}>Change in successful p95 histogram upper bounds: {@comparison.p95_delta_us} µs.</span>
      <span :if={@comparison.failure_delta}>Changes are second build minus first.</span>
      Each measure needs 100 samples per build. This threshold does not establish significance.
    </.notice>
    """
  end

  defp storage(assigns) do
    ~H"""
    <.panel title="Storage and retention">
      <.list>
        <:item title="Cleanup">
          {Phoenix.Naming.humanize(@health.status)} · {utc(@health.last_cleanup_at)}
        </:item>
        <:item title="Oldest minute">{utc(@health.oldest_minute)} · 7-day retention</:item>
        <:item :if={@health.live_bytes} title="Storage">
          {Float.round(@health.live_bytes / 1_048_576, 2)} MiB live · {Float.round(
            @health.physical_bytes / 1_048_576,
            2
          )} MiB on disk · {@health.minute_rows} minute rows
        </:item>
      </.list>
      <.notice :if={@health.pressure} kind="warning">
        Storage is under pressure. Check cleanup and disk space before increasing limits.
      </.notice>
    </.panel>
    """
  end

  defp reason(:no_roster), do: "no independent node roster"
  defp reason(:overlap), do: "overlapping collectors"
  defp reason(:partial), do: "partial minute"
  defp reason(:loss), do: "data loss"
  defp reason(:expired), do: "outside retention"
  defp reason(:no_overlap), do: "no comparable minutes"
  defp reason(:low_timed_volume), do: "too few timed successes for p95"
  defp reason(:p95_overflow), do: "p95 exceeds the histogram range"
  defp reason(other), do: other |> Phoenix.Naming.humanize() |> String.downcase()

  defp error_text(:busy), do: "Another report is running. Refresh to retry."

  defp error_text(:invalid_options),
    do:
      "Choose an operation a unit names, distinct build names for comparisons and settled UTC minutes. The entire range must fit within seven days."

  defp error_text(_), do: "Could not load the report. Refresh to retry."

  defp coverage_text(:partial),
    do:
      "Some minutes are incomplete, not recorded or had no collector. Counts show only observed attempts."

  defp coverage_text(:unknown),
    do: "No independent node roster confirms coverage. Counts show only observed attempts."

  defp utc(time), do: GoodBaseWeb.Format.timestamp(time, empty: "None recorded")
  defp rate(:no_denominator), do: "No eligible attempts"
  defp rate(n), do: "#{Float.round(n * 100, 2)}%"
  defp bound(nil), do: "N/A"
  defp bound(:over_80s), do: ">80 s"
  defp bound(n), do: "≤ #{duration(n)}"
  defp duration(nil), do: "N/A"
  defp duration(n), do: "#{Float.round(n / 1000, 3)} ms"
end
