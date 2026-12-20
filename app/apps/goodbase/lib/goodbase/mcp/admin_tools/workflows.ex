defmodule GoodBase.MCP.AdminTools.Workflows do
  @moduledoc """
  Optional superadmin MCP tools for inspecting pgflow workflows, workers, and
  runs (`GoodBase.Workflows`).

  Include this module in an admin MCP server's `components:`:

      defmodule MyApp.MCP.AdminServer do
        use GoodBase.MCP.Server,
          admin: true,
          name: "my-app-admin",
          version: "1.0.0",
          components: [GoodBase.MCP.AdminTools.Workflows]
      end

  All tools are read-only and require `mcp:read` and a superadmin caller on
  `/admin/mcp`.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.Accounts.Scope
  alias GoodBase.MCP.{Context, Result}
  alias GoodBase.Workflows

  access "get_workflows_overview", scope: :read, superadmin: true

  tool "get_workflows_overview",
       "Get installation-wide pgflow health metrics (24h totals, failures, queue depth, worker counts) and every flow/job definition with its 24h statistics" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      with_superadmin(state, fn ->
        metrics = Workflows.overview()
        definitions = Workflows.list_definitions()

        Result.ok(%{
          metrics: overview_map(metrics),
          definitions: Enum.map(definitions, &definition_map/1)
        })
      end)
    end)
  end

  access "list_workflow_workers", scope: :read, superadmin: true

  tool "list_workflow_workers",
       "List registered pgflow workers with their health status, last heartbeat, active tasks, and 24h completions" do
    param(:limit, :integer, default: 50, minimum: 1, maximum: 100)
    annotations(readOnlyHint: true)

    run(fn %{limit: limit}, state ->
      with_superadmin(state, fn ->
        workers = Workflows.list_workers(limit: limit)
        Result.ok(%{workers: Enum.map(workers, &worker_map/1)})
      end)
    end)
  end

  access "list_workflow_runs", scope: :read, superadmin: true

  tool "list_workflow_runs",
       "List installation-wide pgflow runs, newest first. Pass next_after as after for the next page, and call get_workflow_run for step errors, input, and output" do
    param(:status, :string,
      enum: ["started", "completed", "failed"],
      description: "Filter by run status"
    )

    param(:flow_slug, :string,
      description: "Filter to one flow or job slug; see get_workflows_overview"
    )

    param(:after, :string, description: "The next_after run UUID from the previous page")
    param(:limit, :integer, default: 20, minimum: 1, maximum: 100)
    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn ->
        case parse_uuid(args[:after], "after") do
          {:ok, after_id} ->
            opts =
              [
                status: args[:status],
                flow_slug: args[:flow_slug],
                after: after_id,
                limit: args.limit
              ]
              |> Enum.reject(&match?({_, nil}, &1))

            runs = Workflows.list_runs(opts)
            next_after = if length(runs) == args.limit, do: List.last(runs).run_id

            Result.ok(%{
              runs: Enum.map(runs, &run_summary_map/1),
              next_after: next_after
            })

          {:error, message} ->
            Result.error(message)
        end
      end)
    end)
  end

  access "get_workflow_run", scope: :read, superadmin: true

  tool "get_workflow_run",
       "Fetch one pgflow run by UUID with its ordered step states, step errors, input, and output" do
    param(:id, :string, required: true, description: "Workflow run UUID")
    annotations(readOnlyHint: true)

    run(fn %{id: id}, state ->
      with_superadmin(state, fn ->
        case Workflows.get_run(id) do
          {:ok, run} -> Result.ok(run_detail_map(run))
          {:error, :not_found} -> Result.error("Workflow run not found")
        end
      end)
    end)
  end

  defp with_superadmin(state, fun) do
    if Scope.superadmin?(Context.current().scope) do
      {:ok, fun.(), state}
    else
      {:ok, Result.error("Superadmin access is required"), state}
    end
  end

  defp parse_uuid(nil, _field), do: {:ok, nil}

  defp parse_uuid(value, field) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "#{field} must be a valid UUID"}
    end
  end

  defp overview_map(m) do
    %{
      active_workers: m.active_workers,
      healthy_workers: m.healthy_workers,
      stale_workers: m.stale_workers,
      total_runs_24h: m.total_runs_24h,
      completed_runs_24h: m.completed_runs_24h,
      failed_runs_24h: m.failed_runs_24h,
      running_runs: m.running_runs,
      avg_duration_ms: m.avg_duration_ms,
      queue_depth: m.queue_depth
    }
  end

  defp definition_map(d) do
    %{
      flow_slug: d.flow_slug,
      flow_type: d.flow_type,
      step_count: d.step_count,
      opt_max_attempts: d.opt_max_attempts,
      opt_base_delay: d.opt_base_delay,
      opt_timeout: d.opt_timeout,
      total_runs_24h: d.total_runs_24h,
      completed_runs_24h: d.completed_runs_24h,
      failed_runs_24h: d.failed_runs_24h,
      success_rate_24h: d.success_rate_24h,
      avg_duration_ms: d.avg_duration_ms,
      p95_duration_ms: d.p95_duration_ms
    }
  end

  defp worker_map(w) do
    %{
      worker_id: w.worker_id,
      flow_slug: w.flow_slug,
      queue_name: w.queue_name,
      flow_type: w.flow_type,
      health_status: w.health_status,
      last_heartbeat_at: w.last_heartbeat_at,
      active_tasks: w.active_tasks,
      completed_tasks_24h: w.completed_tasks_24h
    }
  end

  defp run_summary_map(r) do
    %{
      run_id: r.run_id,
      flow_slug: r.flow_slug,
      flow_type: r.flow_type,
      status: r.status,
      started_at: r.started_at,
      completed_at: r.completed_at,
      duration_ms: r.duration_ms,
      total_steps: r.total_steps,
      completed_steps: r.completed_steps,
      failed_steps: r.failed_steps,
      skipped_steps: r.skipped_steps,
      progress_percent: r.progress_percent
    }
  end

  defp run_detail_map(r) do
    steps =
      case r.step_states do
        list when is_list(list) -> Enum.map(list, &step_state_map/1)
        _not_loaded -> []
      end

    %{
      run_id: r.run_id,
      flow_slug: r.flow_slug,
      status: r.status,
      remaining_steps: r.remaining_steps,
      started_at: r.started_at,
      completed_at: r.completed_at,
      failed_at: r.failed_at,
      input: r.input,
      output: r.output,
      step_states: steps
    }
  end

  defp step_state_map(s) do
    %{
      step_slug: s.step_slug,
      status: s.status,
      initial_tasks: s.initial_tasks,
      remaining_tasks: s.remaining_tasks,
      remaining_deps: s.remaining_deps,
      created_at: s.created_at,
      started_at: s.started_at,
      completed_at: s.completed_at,
      failed_at: s.failed_at,
      skipped_at: s.skipped_at,
      error_message: s.error_message,
      skip_reason: s.skip_reason,
      output: s.output
    }
  end
end
