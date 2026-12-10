defmodule GoodBase.Support.Application do
  @moduledoc false

  use Application

  alias GoodBase.Support.Identity
  alias GoodBase.Support.Reminders.{DeliverJob, SweepJob}

  @impl true
  def start(_type, _args) do
    Identity.attach()
    register_debug_log()

    children =
      [
        {Registry, keys: :unique, name: GoodBase.Support.ResponderRegistry},
        {Task.Supervisor, name: GoodBase.Support.ResponderTaskSupervisor}
      ] ++ maybe_reminder_workers()

    opts = [strategy: :one_for_one, name: GoodBase.Support.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp maybe_reminder_workers do
    if is_list(Application.get_env(:goodbase, PgFlow)) do
      [
        Supervisor.child_spec(
          {Task, fn -> start_reminder_workers() end},
          id: :support_reminder_workers,
          restart: :temporary
        )
      ]
    else
      []
    end
  end

  defp start_reminder_workers do
    for job <- [SweepJob, DeliverJob] do
      case PgFlow.start_worker(job) do
        {:ok, _pid} ->
          :ok

        {:error, {:already_started, _pid}} ->
          :ok

        {:error, reason} ->
          require Logger
          Logger.warning("Failed to start #{inspect(job)}: #{inspect(reason)}")
      end
    end
  end

  defp register_debug_log do
    GoodBase.DebugLog.register(
      capture: [
        [:goodbase_support, :session, :created],
        [:goodbase_support, :message, :created],
        [:goodbase_support, :ticket, :created],
        [:goodbase_support, :ticket, :updated],
        [:goodbase_support, :responder, :stop],
        [:goodbase_support, :responder, :exception],
        [:goodbase_support, :rate_limit, :rejected]
      ],
      redact_keys: ["api_key", "visitor_token", "authorization"]
    )
  end
end
