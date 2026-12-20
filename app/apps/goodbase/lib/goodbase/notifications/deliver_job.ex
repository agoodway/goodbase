defmodule GoodBase.Notifications.DeliverJob do
  @moduledoc """
  Delivers notifications (`%{"ids" => [id]}`), enqueued by
  `GoodBase.Notifications.notify/4` in the caller's transaction, so it only
  runs once they have committed. The logic is `run/1` (PgFlow is not started
  in test, so tests call it directly).

  Announce unread in-app rows (`{:notification, id}`, the id only) and
  hand off APNs to its own queue for the entire batch before rendering any
  email. The sweep re-enqueues lost emails with `"broadcast" => false`.

  A send that should be retried makes the job raise after the other rows are
  handled, so PgFlow retries it. A retry may announce a row again; pages
  recount, so that is harmless.
  """
  use PgFlow.Job

  import Ecto.Query
  alias GoodBase.Notifications
  alias GoodBase.Notifications.{Catalog, Emails, Notification}
  alias GoodBase.Notifications.Channels.{InApp, Push}
  alias GoodBase.PgFlow.Telemetry, as: JobTelemetry
  alias GoodBase.Repo

  @batch_size 25
  @job queue: :notification_deliver, max_attempts: 5, base_delay: 30, timeout: 120

  perform do
    fn input, ctx -> JobTelemetry.perform(__MODULE__, ctx, fn -> run(input) end) end
  end

  @doc "Queues bounded recipient batches, raising on failure to roll back the caller's transaction."
  @spec enqueue([String.t()], map()) :: :ok
  def enqueue(ids, opts \\ %{}) do
    ids
    |> Enum.chunk_every(@batch_size)
    |> Enum.each(fn batch ->
      case JobTelemetry.enqueue(__MODULE__, Map.put(opts, "ids", batch)) do
        {:ok, _run_id} -> :ok
        {:error, reason} -> raise "notification delivery not enqueued: #{inspect(reason)}"
      end
    end)
  end

  @doc "Delivers `input`'s notifications. Returns counts, or raises to be retried."
  @spec run(map()) :: map()
  def run(%{"ids" => ids} = input) do
    rows = Repo.all(from n in Notification, where: n.id in ^ids)
    adapters = if Map.get(input, "broadcast", true), do: broadcast(rows), else: []

    results =
      for notification <- rows do
        email = deliver_email(notification)
        with :ok <- deliver_extra(notification, adapters), do: email
      end

    counts = Enum.frequencies_by(results, fn {_, outcome} -> outcome end)

    if Map.has_key?(counts, :send_failed) do
      raise "notification delivery failed: #{counts[:send_failed]} to retry"
    end

    Map.new(counts, fn {outcome, n} -> {Atom.to_string(outcome), n} end)
  end

  defp deliver_email(%Notification{email: :immediate, id: id}), do: Emails.deliver(id)
  defp deliver_email(_), do: {:ok, :none}

  defp broadcast(rows) do
    Enum.each(rows, &announce/1)
    adapters = Catalog.adapters()

    if Push in adapters do
      Push.deliver_batch(for %{channels: %{"push" => "immediate"}} = n <- rows, do: n.id)
    end

    # A product adapter with the same key still uses the regular channel contract.
    List.delete(adapters, Push)
  end

  defp announce(%Notification{in_app: :immediate, read_at: nil} = notification) do
    with {:ok, kind} <- Catalog.fetch(notification.kind),
         true <-
           not kind.recheck_inbox? or
             match?(
               {:ok, _},
               Emails.eligible_scope(Repo.preload(notification, [:user, :account]))
             ) do
      InApp.deliver(notification, nil, %{}, [])
    end
  end

  defp announce(_notification), do: :ok

  defp deliver_extra(n, adapters) do
    with [_ | _] = pending <-
           Enum.filter(adapters, &(n.channels[to_string(&1.key())] == "immediate")),
         n = Repo.preload(n, [:user, :account]),
         {:ok, scope} <- Emails.eligible_scope(n) do
      rendered = Notifications.render(n, scope)

      if Enum.all?(Enum.map(pending, &deliver_channel(&1, n, rendered))),
        do: :ok,
        else: {:error, :send_failed}
    else
      _ -> :ok
    end
  end

  defp deliver_channel(adapter, notification, rendered) do
    case adapter.deliver(notification, notification.user, rendered,
           account_id: notification.account_id
         ) do
      :ok ->
        sent = %{to_string(adapter.key()) => "sent"}

        Repo.update_all(
          from(n in Notification,
            where: n.id == ^notification.id,
            update: [set: [channels: fragment("? || ?", n.channels, type(^sent, :map))]]
          ),
          []
        )

        true

      {:error, _} ->
        false
    end
  end
end
