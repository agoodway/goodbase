defmodule GoodBaseWeb.Admin.WorkflowsLive.Runs do
  @moduledoc """
  Every pgflow run, newest first, for superadmins.

  Filters are a LiveFilter bar and live in the URL query string in its
  PostgREST form (`status=eq.failed`, `flow=eq.<slug>`), so a filtered view
  can be shared. A filter whose operator or value is not usable is ignored.
  """
  use GoodBaseWeb, :live_view

  import GoodBaseWeb.Admin.WorkflowsLive.Index,
    only: [run_status: 1, format_time: 1, format_duration: 1]

  alias GoodBase.Workflows

  @page_size 50
  @statuses ~w(started completed failed)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: "Workflow runs", slugs: Workflows.definition_slugs())
     |> stream_configure(:runs, dom_id: &"run-#{&1.run_id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    config = filter_config(socket.assigns.slugs)
    {parsed, _other_params} = params |> string_params() |> LiveFilter.from_params(config)
    filters = offered_filters(parsed)

    {:noreply,
     socket
     |> LiveFilter.init(config, filters)
     |> assign(list_options: list_options(filters, socket.assigns.slugs))
     |> load_page(nil)}
  end

  @impl true
  def handle_info({:livefilter, :updated, params}, socket) do
    {:noreply, push_patch(socket, to: ~p"/admin/workflows/runs?#{params}")}
  end

  @impl true
  def handle_event("load-more", _params, socket) do
    {:noreply, load_page(socket, socket.assigns.cursor)}
  end

  # Loads one page into the stream: the first when `cursor` is nil (replacing
  # what is shown), otherwise the page after the run `cursor` names.
  defp load_page(socket, cursor) do
    runs = Workflows.list_runs(socket.assigns.list_options ++ [after: cursor, limit: @page_size])

    next_cursor =
      case List.last(runs) do
        last when length(runs) == @page_size -> last.run_id
        _short_page -> nil
      end

    socket
    |> assign(cursor: next_cursor)
    |> assign(empty?: if(cursor, do: false, else: runs == []))
    |> stream(:runs, runs, reset: is_nil(cursor))
  end

  ## Filters

  defp filter_config(slugs) do
    [
      LiveFilter.select(:status,
        label: "Status",
        operators: [:eq],
        options: @statuses,
        always_on: true
      ),
      LiveFilter.select(:flow,
        label: "Flow",
        operators: [:eq],
        options: slugs,
        always_on: true
      )
    ]
  end

  # LiveFilter reads string values only; `?status[]=a` is not a filter.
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

  defp list_options(filters, slugs) do
    for filter <- filters, {:ok, option} <- [list_option(filter, slugs)], do: option
  end

  defp list_option(%{field: :status, operator: :eq, value: status}, _slugs)
       when status in @statuses,
       do: {:ok, {:status, status}}

  defp list_option(%{field: :flow, operator: :eq, value: slug}, slugs) do
    if slug in slugs, do: {:ok, {:flow_slug, slug}}, else: :error
  end

  defp list_option(_filter, _slugs), do: :error

  ## Rendering

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_scope={@current_scope}
      title="Workflow runs"
      active={:workflows}
    >
      <:actions>
        <.button
          id="workflow-runs-back"
          navigate={~p"/admin/workflows"}
          variant="ghost"
          size="sm"
          icon="hero-arrow-left-mini"
        >
          Overview
        </.button>
      </:actions>

      <p class="text-sm text-muted">Runs of every flow and job, newest first. Times are UTC.</p>

      <div id="workflow-runs-filters" class="flex flex-wrap items-center gap-2">
        <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
      </div>

      <.table id="workflow-runs" rows={@streams.runs}>
        <:col :let={{_id, run}} label="Started (UTC)">
          <.link
            navigate={~p"/admin/workflows/runs/#{run.run_id}"}
            class="ui-link whitespace-nowrap font-mono text-xs tabular-nums"
          >
            {format_time(run.started_at)}
          </.link>
        </:col>
        <:col :let={{_id, run}} label="Flow">
          <span class="block max-w-xs truncate font-mono text-xs" title={run.flow_slug}>
            {run.flow_slug}
          </span>
        </:col>
        <:col :let={{_id, run}} label="Type">{run.flow_type}</:col>
        <:col :let={{_id, run}} label="Status"><.run_status status={run.status} /></:col>
        <:col :let={{_id, run}} label="Steps">
          <span class="tabular-nums">
            {run.completed_steps + run.skipped_steps}/{run.total_steps}
          </span>
        </:col>
        <:col :let={{_id, run}} label="Duration">
          <span class="tabular-nums">{format_duration(run.duration_ms)}</span>
        </:col>
      </.table>

      <.empty_state :if={@empty?} id="workflow-runs-empty" icon="hero-inbox" title="No runs match">
        Change or clear the filters to see more runs.
      </.empty_state>

      <.load_more :if={@cursor} id="load-more" phx-click="load-more" />
    </Layouts.admin>
    """
  end
end
