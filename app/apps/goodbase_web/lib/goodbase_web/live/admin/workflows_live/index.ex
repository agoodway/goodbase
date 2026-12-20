defmodule GoodBaseWeb.Admin.WorkflowsLive.Index do
  @moduledoc """
  The workflows overview for superadmins: pgflow's health at a glance.

  Shows the overview numbers, every flow and job definition with its 24-hour
  statistics, the latest failed runs and the workers. It refreshes every
  five seconds while open.
  """
  use GoodBaseWeb, :live_view

  alias GoodBase.Workflows

  @refresh_ms 5_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: :timer.send_interval(@refresh_ms, :refresh)

    {:ok, socket |> assign(page_title: "Workflows") |> load()}
  end

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}

  defp load(socket) do
    assign(socket,
      metrics: Workflows.overview(),
      definitions: Workflows.list_definitions(),
      failures: Workflows.list_runs(status: "failed", limit: 5),
      workers: Workflows.list_workers(limit: 20)
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_scope={@current_scope} title="Workflows" active={:workflows}>
      <:actions>
        <.button
          id="workflows-all-runs"
          navigate={~p"/admin/workflows/runs"}
          variant="ghost"
          size="sm"
          icon="hero-queue-list-mini"
        >
          All runs
        </.button>
      </:actions>

      <p class="text-sm text-muted">
        pgflow flows, jobs and workers across every account. Totals cover the last 24 hours. Times are UTC.
      </p>

      <div id="workflows-stats">
        <.stats>
          <:stat label="Running">{@metrics.running_runs}</:stat>
          <:stat label="Queued tasks">{@metrics.queue_depth}</:stat>
          <:stat label="Runs (24h)" description={"#{@metrics.completed_runs_24h} completed"}>
            {@metrics.total_runs_24h}
          </:stat>
          <:stat label="Failed (24h)">{@metrics.failed_runs_24h}</:stat>
          <:stat label="Avg duration (24h)">{format_duration(@metrics.avg_duration_ms)}</:stat>
          <:stat label="Healthy workers" description={"#{@metrics.stale_workers} stale"}>
            {@metrics.healthy_workers}
          </:stat>
        </.stats>
      </div>

      <.panel id="workflows-definitions" title="Flows and jobs" icon="hero-squares-2x2">
        <.table
          id="workflows-definitions-table"
          rows={@definitions}
          row_id={&"definition-#{&1.flow_slug}"}
          empty={@definitions == []}
        >
          <:col :let={definition} label="Name">
            <.link
              navigate={~p"/admin/workflows/runs?#{[flow: "eq." <> definition.flow_slug]}"}
              class="ui-link font-mono text-xs"
              title={"Show #{definition.flow_slug} runs"}
            >
              {definition.flow_slug}
            </.link>
          </:col>
          <:col :let={definition} label="Type">{definition.flow_type}</:col>
          <:col :let={definition} label="Steps">{definition.step_count}</:col>
          <:col :let={definition} label="Runs (24h)">{definition.total_runs_24h}</:col>
          <:col :let={definition} label="Failed (24h)">
            <.status_badge :if={definition.failed_runs_24h > 0} kind="error">
              {definition.failed_runs_24h} failed
            </.status_badge>
            <span :if={definition.failed_runs_24h == 0}>0</span>
          </:col>
          <:col :let={definition} label="Avg duration">
            {format_duration(definition.avg_duration_ms)}
          </:col>
          <:empty_state>
            <.empty_state icon="hero-squares-2x2" title="No flows or jobs yet">
              Definitions appear once their migrations run or a worker compiles them.
            </.empty_state>
          </:empty_state>
        </.table>
      </.panel>

      <.panel id="workflows-failures" title="Latest failures" icon="hero-exclamation-triangle">
        <.table
          id="workflows-failures-table"
          rows={@failures}
          row_id={&"failure-#{&1.run_id}"}
          empty={@failures == []}
        >
          <:col :let={run} label="Started (UTC)">
            <.link
              navigate={~p"/admin/workflows/runs/#{run.run_id}"}
              class="ui-link whitespace-nowrap font-mono text-xs tabular-nums"
            >
              {format_time(run.started_at)}
            </.link>
          </:col>
          <:col :let={run} label="Flow"><span class="font-mono text-xs">{run.flow_slug}</span></:col>
          <:col :let={run} label="Steps">{run.failed_steps} of {run.total_steps} failed</:col>
          <:empty_state>
            <.empty_state icon="hero-check-circle" title="No failed runs">
              Failed runs show here with a link to their steps and errors.
            </.empty_state>
          </:empty_state>
        </.table>
      </.panel>

      <.panel id="workflows-workers" title="Workers" icon="hero-cpu-chip">
        <.table
          id="workflows-workers-table"
          rows={@workers}
          row_id={&"worker-#{&1.worker_id}"}
          empty={@workers == []}
        >
          <:col :let={worker} label="Queue">
            <span class="font-mono text-xs">{worker.flow_slug}</span>
          </:col>
          <:col :let={worker} label="Health"><.health status={worker.health_status} /></:col>
          <:col :let={worker} label="Last heartbeat (UTC)">
            <span class="whitespace-nowrap font-mono text-xs tabular-nums">
              {format_time(worker.last_heartbeat_at)}
            </span>
          </:col>
          <:col :let={worker} label="Active tasks">{worker.active_tasks}</:col>
          <:col :let={worker} label="Done (24h)">{worker.completed_tasks_24h}</:col>
          <:empty_state>
            <.empty_state icon="hero-cpu-chip" title="No workers have registered">
              Workers register when the application starts pgflow with its jobs and flows.
            </.empty_state>
          </:empty_state>
        </.table>
      </.panel>
    </Layouts.admin>
    """
  end

  attr :status, :string, required: true

  @doc "A run or step status in words; failures stand out."
  def run_status(assigns) do
    ~H"""
    <.status_badge kind={status_kind(@status)} dot={@status == "started"}>
      {status_label(@status)}
    </.status_badge>
    """
  end

  defp status_kind("completed"), do: "primary"
  defp status_kind("failed"), do: "error"
  defp status_kind(_status), do: "neutral"

  defp status_label("started"), do: "running"
  defp status_label(status), do: status

  attr :status, :string, required: true

  defp health(assigns) do
    ~H"""
    <.status_badge
      kind={
        if @status == "healthy",
          do: "primary",
          else: if(@status == "dead", do: "error", else: "neutral")
      }
      dot={@status == "healthy"}
    >
      {@status}
    </.status_badge>
    """
  end

  @doc "Formats a UTC time to the second, or a dash for none."
  def format_time(nil), do: "—"
  def format_time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S")

  @doc """
  Formats a duration in milliseconds: `850ms`, `4.2s`, `3m 05s`, `2h 10m`.
  """
  def format_duration(nil), do: "—"

  def format_duration(%Decimal{} = ms),
    do: ms |> Decimal.round() |> Decimal.to_integer() |> format_duration()

  def format_duration(ms) when is_float(ms), do: ms |> round() |> format_duration()
  def format_duration(ms) when ms < 1_000, do: "#{ms}ms"
  def format_duration(ms) when ms < 60_000, do: "#{Float.round(ms / 1_000, 1)}s"

  def format_duration(ms) when ms < 3_600_000 do
    seconds = div(ms, 1_000)
    "#{div(seconds, 60)}m #{pad(rem(seconds, 60))}s"
  end

  def format_duration(ms) do
    minutes = div(ms, 60_000)
    "#{div(minutes, 60)}h #{pad(rem(minutes, 60))}m"
  end

  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")
end
