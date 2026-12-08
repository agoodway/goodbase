defmodule GoodBase.Notifications.DeliverJob do
  @moduledoc """
  Delivers notifications (`%{"ids" => [id]}`), enqueued by
  `GoodBase.Notifications.notify/4` in the caller's transaction, so it only
  runs once they have committed. The logic is `run/1` (PgFlow is not started
  in test, so tests call it directly).

  For each row still present: an unread in-app row is announced on its
  recipient's topic (`{:notification, id}`, the id only), then an immediate
  email is sent (`GoodBase.Notifications.Emails`). The sweep re-enqueues
  lost emails with `"broadcast" => false`.

  A send that should be retried makes the job raise after the other rows are
  handled, so PgFlow retries it. A retry may announce a row again; pages
  recount, so that is harmless.
  """
  use PgFlow.Job

  alias GoodBase.Notifications
  alias GoodBase.Notifications.{Emails, Notification}
  alias GoodBase.Repo

  @job queue: :notification_deliver, max_attempts: 5, base_delay: 30, timeout: 120

  perform do
    fn input, _ctx -> run(input) end
  end

  @doc "Delivers `input`'s notifications. Returns counts, or raises to be retried."
  @spec run(map()) :: map()
  def run(%{"ids" => ids} = input) do
    broadcast? = Map.get(input, "broadcast", true)

    results =
      for id <- ids, %Notification{} = notification <- [Repo.get(Notification, id)] do
        if broadcast?, do: announce(notification)

        if notification.email == :immediate, do: Emails.deliver(id), else: {:ok, :none}
      end

    counts = Enum.frequencies_by(results, fn {_, outcome} -> outcome end)

    if Map.has_key?(counts, :send_failed) do
      raise "notification email not sent: #{counts[:send_failed]} to retry"
    end

    Map.new(counts, fn {outcome, n} -> {Atom.to_string(outcome), n} end)
  end

  defp announce(%Notification{in_app: :immediate, read_at: nil} = notification) do
    Phoenix.PubSub.broadcast(
      GoodBase.PubSub,
      Notifications.topic(notification.account_id, notification.user_id),
      {:notification, notification.id}
    )
  end

  defp announce(_notification), do: :ok
end
