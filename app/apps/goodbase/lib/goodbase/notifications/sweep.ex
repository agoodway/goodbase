defmodule GoodBase.Notifications.Sweep do
  @moduledoc """
  The notification sweep (`GoodBase.Notifications.SweepJob`, every minute), a
  safety net for the delivery job enqueued in `notify/4`'s transaction.

  Immediate email rows older than `email_grace/0` seconds with no terminal
  marker, fewer than 5 provider attempts and no live lease get a delivery job
  again (without the in-app announcement), at most 500 per run. A row whose
  5 attempts are used up and whose lease is free is marked failed.

  At most one run works at a time: it holds the session advisory lock
  `hashtext('notification_sweep')` on one checked-out connection, and a run
  that finds it taken does nothing. Logs counts only.
  """

  import Ecto.Query

  require Logger

  alias GoodBase.Notifications.{DeliverJob, Emails, Notification}
  alias GoodBase.Repo

  @batch 500
  @email_grace 600

  @doc "How old (seconds) an unsent immediate email row is before recovery (600)."
  @spec email_grace() :: pos_integer()
  def email_grace, do: @email_grace

  @doc "Runs one sweep. Returns counts."
  @spec run() :: map()
  def run do
    Repo.checkout(fn ->
      if locked?("SELECT pg_try_advisory_lock(hashtext('notification_sweep'))") do
        try do
          sweep(DateTime.utc_now())
        after
          locked?("SELECT pg_advisory_unlock(hashtext('notification_sweep'))")
        end
      else
        %{"skipped" => true}
      end
    end)
  end

  defp locked?(sql), do: match?(%{rows: [[true]]}, Repo.query!(sql))

  defp sweep(now) do
    pending =
      from(n in Notification,
        where: n.email == :immediate,
        where: is_nil(n.email_sent_at),
        where: is_nil(n.email_failed_at),
        where: is_nil(n.email_skipped_at),
        where: is_nil(n.email_lease_until) or n.email_lease_until < ^now
      )

    ids =
      from(n in pending,
        where: n.email_attempts < ^Emails.max_attempts(),
        where: n.inserted_at < ^DateTime.add(now, -@email_grace, :second),
        order_by: n.inserted_at,
        limit: @batch,
        select: n.id
      )
      |> Repo.all()

    if ids != [] do
      {:ok, _run_id} = PgFlow.enqueue(DeliverJob, %{"ids" => ids, "broadcast" => false})
    end

    {failed, _} =
      from(n in pending, where: n.email_attempts >= ^Emails.max_attempts())
      |> Repo.update_all(set: [email_failed_at: now, email_lease_until: nil])

    if ids != [] or failed > 0 do
      Logger.info("notification sweep requeued=#{length(ids)} failed=#{failed}")
    end

    %{"requeued" => length(ids), "failed" => failed}
  end
end
