defmodule GoodBase.Routines.MCP.FlowTools do
  @moduledoc """
  Generic MCP tools for the pgflow flows in `GoodBase.Routines.Registry`.

  Nothing here names a specific flow.

  Runs belong to the account of the request's `GoodBase.MCP.Context`:
  `get_run` and `list_runs` only show runs that account started.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.MCP.{Context, Result}
  alias GoodBase.Routines.{Registry, Runs}

  access "list_flows", scope: :read, permission: "routines:view"

  tool "list_flows", "List the durable workflows that can be started" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      {:ok, Result.ok(%{flows: Enum.map(Registry.flows(), &summary/1)}), state}
    end)
  end

  access "describe_flow", scope: :read, permission: "routines:view"

  tool "describe_flow", "Show a workflow's steps, dependencies and retry options" do
    param(:flow, :string, required: true, description: "Flow slug from list_flows")
    annotations(readOnlyHint: true)

    run(fn %{flow: slug}, state ->
      with_flow(slug, state, fn flow ->
        definition = flow.__pgflow_definition__()

        Result.ok(
          Map.merge(summary(flow), %{
            module: inspect(flow),
            options: Map.new(definition.opts),
            steps: Enum.map(definition.steps, &step_map/1)
          })
        )
      end)
    end)
  end

  access "start_flow", scope: :write, permission: "routines:run"

  tool "start_flow", "Start a durable workflow run and return its run_id" do
    param(:flow, :string, required: true, description: "Flow slug from list_flows")
    param(:input, :object, default: %{}, description: "JSON input passed to the flow")

    run(fn %{flow: slug, input: input}, state ->
      with_flow(slug, state, fn flow ->
        case Runs.start_flow(flow, input, Context.current().scope) do
          {:ok, run_id} -> Result.ok(%{run_id: run_id, flow: slug, status: "started"})
          {:error, reason} -> Result.error("Could not start #{slug}: #{inspect(reason)}")
        end
      end)
    end)
  end

  access "get_run", scope: :read, permission: "routines:view"

  tool "get_run", "Get a workflow run's status, output and step states" do
    param(:run_id, :string, required: true, description: "Run id returned by start_flow")
    annotations(readOnlyHint: true)

    run(fn %{run_id: run_id}, state ->
      with {:ok, run} <- Runs.fetch(Context.current().scope, run_id),
           {:ok, _flow} <- Registry.fetch_flow(run.flow_slug) do
        {:ok, Result.ok(run_map(run)), state}
      else
        _not_found -> {:ok, Result.error("No run #{run_id}"), state}
      end
    end)
  end

  access "list_runs", scope: :read, permission: "routines:view"

  tool "list_runs", "List recent workflow runs, newest first" do
    param(:flow, :string, description: "Only runs of this flow slug")

    param(:status, :string,
      enum: ["started", "completed", "failed"],
      description: "Only runs in this status"
    )

    param(:limit, :integer, default: 20, minimum: 1, maximum: 100)
    annotations(readOnlyHint: true)

    run(fn args, state ->
      slugs = Enum.map(Registry.flows(), &Registry.flow_slug/1)
      wanted = if args[:flow], do: Enum.filter(slugs, &(&1 == args.flow)), else: slugs

      runs =
        Runs.list(Context.current().scope,
          flow_slugs: wanted,
          status: args[:status],
          limit: args.limit
        )

      {:ok, Result.ok(%{runs: runs}), state}
    end)
  end

  defp with_flow(slug, state, fun) do
    case Registry.fetch_flow(slug) do
      {:ok, flow} -> {:ok, fun.(flow), state}
      :error -> {:ok, Result.error("Unknown flow #{slug}. Call list_flows."), state}
    end
  end

  defp summary(flow) do
    %{
      slug: Registry.flow_slug(flow),
      description: flow_description(flow),
      steps: Enum.map(flow.__pgflow_definition__().steps, & &1.slug)
    }
  end

  defp flow_description(flow) do
    if function_exported?(flow, :description, 0), do: flow.description()
  end

  defp step_map(step) do
    %{slug: step.slug, type: step.step_type, depends_on: step.depends_on}
  end

  defp run_map(run) do
    %{
      run_id: run.run_id,
      flow: run.flow_slug,
      status: run.status,
      input: run.input,
      output: run.output,
      started_at: run.started_at,
      completed_at: run.completed_at,
      failed_at: run.failed_at,
      steps:
        for state <- run.step_states do
          Map.take(state, [:step_slug, :status, :output, :error_message, :skip_reason])
        end
    }
  end
end
