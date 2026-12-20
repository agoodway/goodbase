defmodule GoodBase.Notifications.Sweep do
  @moduledoc """
  The notification sweep (`GoodBase.Notifications.SweepJob`, every minute), a
  safety net for the delivery job enqueued in `notify/4`'s transaction.

  Immediate email rows older than `email_grace/0` seconds with no terminal
  marker, fewer than 5 provider attempts and no live lease get a delivery job
  again (without the in-app announcement), at most 500 per run. A row whose
  5 attempts are used up and whose lease is free is marked failed.
  The sweep also removes up to 500 expired push registrations per run.

  At most one run works at a time: it holds the session advisory lock
  `hashtext('notification_sweep')` on one checked-out connection, and a run
  that finds it taken does nothing. Logs counts only.
  """

  import Ecto.Query

  require Logger

  alias GoodBase.AdvisoryLock
  alias GoodBase.Notifications.{DeliverJob, Emails, Notification, PushDevices}
  alias GoodBase.Repo

  @batch 500
  @email_grace 600

  @doc "How old (seconds) an unsent immediate email row is before recovery (600)."
  @spec email_grace() :: pos_integer()
  def email_grace, do: @email_grace

  @doc "Runs one sweep. Returns counts."
  @spec run() :: map()
  def run do
    case AdvisoryLock.try_run("notification_sweep", fn -> sweep(DateTime.utc_now()) end) do
      {:ok, counts} -> counts
      :locked -> %{"skipped" => true}
      {:error, exception} -> raise exception
    end
  end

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

    DeliverJob.enqueue(ids, %{"broadcast" => false})

    {failed, _} =
      from(n in pending, where: n.email_attempts >= ^Emails.max_attempts())
      |> Repo.update_all(set: [email_failed_at: now, email_lease_until: nil])

    expired = PushDevices.prune_expired(@batch)

    if ids != [] or failed > 0 or expired > 0 do
      Logger.info(
        "notification sweep requeued=#{length(ids)} failed=#{failed} expired_devices=#{expired}"
      )
    end

    %{"requeued" => length(ids), "failed" => failed, "expired_devices" => expired}
  end
end
