defmodule GoodBase.Webhooks.Retention do
  @moduledoc """
  Deletes webhook events older than `retention_days` (default 30, from
  `config :goodbase_webhooks, GoodBase.Webhooks`), with their deliveries and
  attempts. Run daily by `GoodBase.Webhooks.RetentionJob`.
  """

  import Ecto.Query

  alias GoodBase.Repo
  alias GoodBase.Webhooks.Event

  @doc "Deletes expired events. Returns counts."
  @spec run(DateTime.t()) :: map()
  def run(now \\ DateTime.utc_now()) do
    days =
      :goodbase_webhooks
      |> Application.get_env(GoodBase.Webhooks, [])
      |> Keyword.get(:retention_days, 30)

    cutoff = DateTime.add(now, -days * 86_400)
    {deleted, _} = Repo.delete_all(from e in Event, where: e.inserted_at < ^cutoff)
    %{"deleted" => deleted}
  end
end
