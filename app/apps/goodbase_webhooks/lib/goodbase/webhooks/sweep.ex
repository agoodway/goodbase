defmodule GoodBase.Webhooks.Sweep do
  @moduledoc """
  The webhook sweep (`GoodBase.Webhooks.SweepJob`, every minute), a safety
  net for the delivery jobs: it covers an enqueue lost to a crash between
  commit and job start, and a retry whose `PgFlow.enqueue_at/3` failed.

  Pending deliveries more than 60 seconds past their `next_attempt_at`, with
  a free lease and an enabled endpoint, get a delivery job again, at most
  500 per run. At most one run works at a time, under the advisory lock
  `hashtext('webhook_sweep')`.
  """

  import Ecto.Query

  alias GoodBase.AdvisoryLock
  alias GoodBase.Repo
  alias GoodBase.Webhooks.{Delivery, Endpoint}
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.Event, as: InboundEvent

  @batch 500
  @grace 60

  @doc "Runs one sweep across outbound deliveries and inbound events. Returns counts."
  @spec run() :: map()
  def run do
    case AdvisoryLock.try_run("webhook_sweep", fn -> sweep(DateTime.utc_now()) end) do
      {:ok, counts} -> counts
      :locked -> %{"skipped" => true}
      {:error, exception} -> raise exception
    end
  end

  defp sweep(now) do
    cutoff = DateTime.add(now, -@grace)

    outbound_ids =
      from(d in Delivery,
        join: e in Endpoint,
        on: e.id == d.endpoint_id,
        where: d.status == :pending and e.enabled,
        where: d.next_attempt_at < ^cutoff,
        where: is_nil(d.lease_until) or d.lease_until < ^now,
        order_by: d.next_attempt_at,
        limit: @batch,
        select: d.id
      )
      |> Repo.all()

    if outbound_ids != [], do: GoodBase.Webhooks.enqueue!(%{"ids" => outbound_ids})

    inbound_ids =
      from(ev in InboundEvent,
        where: ev.status == :pending,
        where: ev.next_attempt_at < ^cutoff,
        where: is_nil(ev.lease_until) or ev.lease_until < ^now,
        order_by: ev.next_attempt_at,
        limit: @batch,
        select: ev.id
      )
      |> Repo.all()

    if inbound_ids != [], do: Inbound.enqueue!(%{"ids" => inbound_ids})

    %{"enqueued" => length(outbound_ids) + length(inbound_ids)}
  end
end
