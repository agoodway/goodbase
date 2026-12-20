defmodule GoodBase.CDC.Triggers.ActionJob do
  @moduledoc "One authorized PgFlow worker for deployment-registered product actions."
  use PgFlow.Job
  use GoodBase.PgFlow.PluginGroup
  alias GoodBase.Accounts.Scope
  alias GoodBase.CDC
  alias GoodBase.CDC.Triggers.{Dispatch, Evidence, Rules}
  alias GoodBase.Spending

  @job queue: :cdc_action, max_attempts: 3, base_delay: 30, timeout: 60
  perform do
    &__MODULE__.execute_authorized/2
  end

  defp execute(:job, _input, ctx), do: Dispatch.step(__MODULE__, ctx)

  @doc "Prepares a call or applies a local effect under Dispatch's receipt lock."
  def perform_action(scope, row, id, key, phase) do
    rule = Rules.rules()[row["rule"]]
    {:action, action} = rule[:target]
    adapter = Rules.settings()[:action_adapter]
    ctx = %{scope: scope, execution_id: id, effect_key: key, max_retries: 0, payment: :unpaid}

    case {rule[:spending], phase} do
      {nil, :initial} ->
        run(adapter, action, row, ctx)

      {operation, :initial} ->
        case adapter.request(action, row["input"], ctx) do
          {:ok, request} -> {:dispatch, fn -> pay(ctx, operation, row["id"], request) end}
          :retry -> :retry
          _ -> :denied
        end

      {_, {:settled, {:ok, payment}}} ->
        run(adapter, action, row, %{ctx | payment: payment})

      {_, {:settled, status}} ->
        status
    end
  end

  defp run(adapter, action, row, ctx) do
    case adapter.run(action, row["input"], ctx) do
      {:ok, reference} ->
        {:ok, ^reference} = Ecto.UUID.cast(reference)

        Evidence.worker(ctx.scope, row, "action_result", %{
          record_id: reference,
          call_id: call_id(ctx.payment)
        })

        :ok

      status when status in [:ok, :denied, :retry, :stale, :investigate] ->
        status

      _ ->
        raise "invalid action result"
    end
  end

  defp call_id(:unpaid), do: nil
  defp call_id({:confirmed, id, _}), do: id
  defp call_id({:existing, id}), do: id

  defp pay(ctx, operation, intent, request) do
    with {:ok, root} <- Spending.open(ctx.scope, operation, intent, __MODULE__),
         {:ok, outcome, %{id: id, state: "confirmed"}} <-
           Spending.call(ctx.scope, root, ctx.effect_key, request) do
      {:ok, {:confirmed, id, outcome}}
    else
      {:existing, %{id: id, state: "confirmed"}} ->
        {:ok, {:existing, id}}

      {:existing, %{state: state}}
      when state in ["reserved", "sending", "uncertain", "estimated"] ->
        :investigate

      {:error, :conflict} ->
        :investigate

      {:error, reason, _} when reason in [:uncertain, :conflict] ->
        :investigate

      {:error, :paused} ->
        :retry

      {:error, :paused, _} ->
        :investigate

      {:error, reason, _} when reason in [:execution_limit, :daily_limit, :period_limit] ->
        :budget_exhausted

      {:error, :unavailable} ->
        :retry

      {:error, :unavailable, _} ->
        :retry

      _ ->
        :denied
    end
  end

  @doc "Fences open, reserve and claim against current delegation and rule policy."
  def authorize_spending(scope, intent, operation, op) do
    with true <- Dispatch.live?(),
         true <- op.lifetime["calls"] == 1 and op.timeout in 1..50,
         row when is_map(row) <- Dispatch.locked(intent, scope.account.id, "running"),
         true <- row["rule"] == op.rule,
         true <- running?(row["execution_id"]),
         {:ok, current, rule} <- Dispatch.authorize(row),
         {:action, _} <- rule[:target],
         true <- rule[:spending] == operation and rule[:permission] == op.permission,
         true <-
           Scope.principal(current) == Scope.principal(scope) and
             current.execution == scope.execution do
      :ok
    else
      _ -> :denied
    end
  end

  defp running?(execution) do
    CDC.query(
      """
      SELECT 1 FROM cdc_trigger_executions e
      JOIN pgflow.runs r ON r.run_id=e.run_id AND r.status='started'
      JOIN pgflow.step_tasks t ON t.run_id=r.run_id AND t.status='started'
      WHERE e.id=$1::text::uuid AND e.outcome IS NULL
        AND r.flow_slug=$2 AND r.input=jsonb_build_object('execution_id',e.id::text)
      FOR SHARE OF t
      """,
      [execution, to_string(__pgflow_slug__())]
    ).num_rows == 1
  end
end
