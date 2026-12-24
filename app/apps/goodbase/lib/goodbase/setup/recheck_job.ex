defmodule GoodBase.Setup.RecheckJob do
  @moduledoc """
  Reruns every setup check in the background so the admin banner notices drift.

  The job ticks every minute and runs `GoodBase.Setup.refresh/0` only when the
  last saved run, background or from `/admin/setup`, is at least
  `setup:recheck_interval_minutes` old. An interval of 0 turns it off. Each step
  that was `:done` and no longer is emits `regressed_event/0` with the
  provider key and step id, and logs a warning.

  Where pg_cron is not installed the schedule never fires; call `run/0` from an
  external scheduler every minute instead.
  """
  use PgFlow.Job

  require Logger

  alias GoodBase.PgFlow.Telemetry, as: JobTelemetry
  alias GoodBase.{Settings, Setup}

  @regressed_event [:goodbase, :setup, :regressed]
  # A tick that lands a few seconds before the interval ends still runs, so a
  # 15 minute interval does not drift to 16 minutes.
  @slack_seconds 30

  @job queue: :setup_recheck, max_attempts: 1, timeout: 120, cron: "* * * * *"

  perform do
    fn _input, ctx -> JobTelemetry.perform(__MODULE__, ctx, fn -> run() end) end
  end

  @doc "The telemetry event emitted for each step that stopped being `:done`."
  @spec regressed_event() :: :telemetry.event_name()
  def regressed_event, do: @regressed_event

  @doc """
  Refreshes the setup report when the interval has passed. Returns
  `%{status: :skipped}`, or `%{status: :ran, regressed: count}`.
  """
  @spec run() :: %{
          required(:status) => :skipped | :ran,
          optional(:regressed) => non_neg_integer()
        }
  def run do
    minutes = Settings.get("setup:recheck_interval_minutes")
    previous = Setup.cached()

    if providers?() and due?(previous.checked_at, minutes) do
      regressed = regressions(previous.report, Setup.refresh())
      Enum.each(regressed, &emit/1)
      %{status: :ran, regressed: length(regressed)}
    else
      %{status: :skipped}
    end
  end

  defp providers? do
    :goodbase
    |> Application.get_env(:setup_providers, [])
    |> Enum.any?(fn {_key, mod} -> mod not in [nil, false] end)
  end

  defp due?(_checked_at, 0), do: false
  defp due?(nil, _minutes), do: true

  defp due?(checked_at, minutes),
    do: DateTime.diff(DateTime.utc_now(), checked_at) + @slack_seconds >= minutes * 60

  defp regressions(previous, current) do
    done =
      MapSet.new(
        for %{key: key, steps: steps} <- previous,
            %{status: :done, id: id} <- steps,
            do: {key, id}
      )

    for %{key: key, steps: steps} <- current,
        step <- steps,
        step.status != :done and MapSet.member?(done, {key, step.id}),
        do: {key, step}
  end

  defp emit({key, step}) do
    :telemetry.execute(@regressed_event, %{count: 1}, %{
      provider: key,
      step_id: step.id,
      status: step.status
    })

    Logger.warning("Setup step #{key}/#{step.id} regressed from done to #{step.status}")
  end
end
