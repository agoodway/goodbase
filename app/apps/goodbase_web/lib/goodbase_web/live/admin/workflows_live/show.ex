defmodule GoodBaseWeb.Admin.WorkflowsLive.Show do
  @moduledoc """
  One pgflow run: its fields, its steps in execution order with their
  errors, and its input and output as JSON. A running run refreshes every
  five seconds while open.

  An unknown or malformed id answers 404.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.Admin.WorkflowsLive.Index,
    only: [run_status: 1, format_time: 1, format_duration: 1]

  alias GoodBase.Workflows

  @refresh_ms 5_000

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case Workflows.get_run(id) do
      {:ok, run} ->
        if connected?(socket) and run.status == "started",
          do: :timer.send_interval(@refresh_ms, :refresh)

        {:ok, socket |> assign(page_title: run.flow_slug, run_id: id) |> assign_run(run)}

      {:error, :not_found} ->
        raise GoodBaseWeb.NotFoundError
    end
  end

  @impl true
  def handle_info(:refresh, socket) do
    case Workflows.get_run(socket.assigns.run_id) do
      {:ok, run} -> {:noreply, assign_run(socket, run)}
      {:error, :not_found} -> {:noreply, socket}
    end
  end

  defp assign_run(socket, run) do
    assign(socket,
      run: run,
      duration_ms: duration_ms(run.started_at, run.completed_at || run.failed_at),
      input: Jason.encode!(run.input, pretty: true),
      output: run.output && Jason.encode!(run.output, pretty: true)
    )
  end

  defp duration_ms(nil, _finished_at), do: nil

  defp duration_ms(started_at, nil),
    do: DateTime.diff(DateTime.utc_now(), started_at, :millisecond)

  defp duration_ms(started_at, finished_at),
    do: DateTime.diff(finished_at, started_at, :millisecond)

  defp finished_at(state), do: state.completed_at || state.failed_at || state.skipped_at

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Workflow run"
      active={:workflows}
    >
      <:actions>
        <.button
          id="workflow-run-back"
          navigate={~p"/admin/workflows/runs"}
          variant="ghost"
          size="sm"
          icon="hero-arrow-left-mini"
        >
          All runs
        </.button>
      </:actions>

      <p id="workflow-run-flow" class="font-mono text-base">{@run.flow_slug}</p>

      <.panel id="workflow-run" title="Run" icon="hero-play">
        <.list>
          <:item title="Flow">
            <.text_link
              id="workflow-run-flow-link"
              navigate={~p"/admin/workflows/runs?#{[flow: "eq." <> @run.flow_slug]}"}
              title="Show this flow's runs"
            >
              {@run.flow_slug}
            </.text_link>
          </:item>
          <:item title="Status"><.run_status status={@run.status} /></:item>
          <:item title="Started (UTC)">
            <span class="font-mono tabular-nums">{format_time(@run.started_at)}</span>
          </:item>
          <:item title="Finished (UTC)">
            <span class="font-mono tabular-nums">
              {format_time(@run.completed_at || @run.failed_at)}
            </span>
          </:item>
          <:item title="Duration">{format_duration(@duration_ms)}</:item>
          <:item title="Id"><span class="font-mono text-muted">{@run.run_id}</span></:item>
        </.list>
      </.panel>

      <.panel id="workflow-run-steps" title="Steps" icon="hero-queue-list">
        <.table
          id="workflow-run-steps-table"
          rows={@run.step_states}
          row_id={&"step-#{&1.step_slug}"}
          empty={@run.step_states == []}
        >
          <:col :let={state} label="Step">
            <span class="font-mono text-xs">{state.step_slug}</span>
          </:col>
          <:col :let={state} label="Status"><.run_status status={state.status} /></:col>
          <:col :let={state} label="Started (UTC)">
            <span class="whitespace-nowrap font-mono text-xs tabular-nums">
              {format_time(state.started_at)}
            </span>
          </:col>
          <:col :let={state} label="Duration">
            {format_duration(state.started_at && duration_ms(state.started_at, finished_at(state)))}
          </:col>
          <:col :let={state} label="Error">
            <%!-- On one line: pre-wrap would show the template's indentation. --%>
            <span
              :if={state.error_message || state.skip_reason}
              data-role="step-error"
              class="block max-w-md whitespace-pre-wrap break-words font-mono text-xs"
              phx-no-format
            >{state.error_message || state.skip_reason}</span>
            <span :if={!(state.error_message || state.skip_reason)}>—</span>
          </:col>
          <:empty_state>
            <.empty_state icon="hero-queue-list" title="No steps have started">
              Steps show here once pgflow creates them for this run.
            </.empty_state>
          </:empty_state>
        </.table>
      </.panel>

      <.code_block id="workflow-run-input" title="Input">
        <:source>{@input}</:source>
      </.code_block>

      <.code_block :if={@output} id="workflow-run-output" title="Output">
        <:source>{@output}</:source>
      </.code_block>
    </Layouts.admin>
    """
  end
end
