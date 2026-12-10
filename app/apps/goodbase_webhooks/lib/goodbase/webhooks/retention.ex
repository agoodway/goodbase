defmodule GoodBase.Webhooks.Retention do
  @moduledoc """
  Deletes webhook events older than `retention_days` (default 30, from
  `config :goodbase_webhooks, GoodBase.Webhooks`), with their deliveries and
  attempts. Run daily by `GoodBase.Webhooks.RetentionJob`.
  """

  import Ecto.Query

  alias GoodBase.Repo
  alias GoodBase.Webhooks.Event
  alias GoodBase.Webhooks.Inbound.Event, as: InboundEvent

  @doc "Deletes expired outbound and inbound events. Returns counts."
  @spec run(DateTime.t()) :: map()
  def run(now \\ DateTime.utc_now()) do
    config = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks, [])
    days = Keyword.get(config, :retention_days, 30)
    inbound_days = Keyword.get(config, :inbound_retention_days, days)

    outbound_cutoff = DateTime.add(now, -days * 86_400)
    inbound_cutoff = DateTime.add(now, -inbound_days * 86_400)

    {outbound_deleted, _} =
      Repo.delete_all(from e in Event, where: e.inserted_at < ^outbound_cutoff)

    {inbound_deleted, _} =
      Repo.delete_all(from e in InboundEvent, where: e.received_at < ^inbound_cutoff)

    %{"deleted" => outbound_deleted + inbound_deleted}
  end
end
