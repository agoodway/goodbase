defmodule GoodBase.Notifications.Retention do
  @moduledoc """
  The daily retention pass (`GoodBase.Notifications.RetentionJob`): deletes
  notifications older than `GoodBase.Notifications.retention_days/0`, and the
  notifications and preferences of kinds no longer in the catalog, in batches
  of 1,000. Reads already exclude such rows; this reclaims the space. Logs
  counts only.
  """

  import Ecto.Query

  require Logger

  alias GoodBase.Notifications
  alias GoodBase.Notifications.{Catalog, Notification, Preference}
  alias GoodBase.Repo

  @batch 1_000

  @doc "Runs one pass. Returns `%{\"deleted\" => count}` of notifications deleted."
  @spec run() :: map()
  def run do
    since = Notifications.live_since()
    names = MapSet.to_list(Catalog.names())

    deleted =
      delete_in_batches(
        from(n in Notification, where: n.inserted_at < ^since or n.kind not in ^names)
      )

    {prefs, _} = Repo.delete_all(from p in Preference, where: p.kind not in ^names)

    if deleted > 0 or prefs > 0 do
      Logger.info("notification retention deleted=#{deleted} preferences=#{prefs}")
    end

    %{"deleted" => deleted}
  end

  defp delete_in_batches(query, total \\ 0) do
    ids = Repo.all(from n in query, select: n.id, limit: @batch)

    case Repo.delete_all(from n in Notification, where: n.id in ^ids) do
      {n, _} when n < @batch -> total + n
      {n, _} -> delete_in_batches(query, total + n)
    end
  end
end
