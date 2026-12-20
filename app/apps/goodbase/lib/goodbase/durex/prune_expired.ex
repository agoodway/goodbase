defmodule GoodBase.Durex.PruneExpired do
  @moduledoc """
  Reclaims expired checkpoint rows from the PostgreSQL Durex store
  (`DELETE FROM "<prefix>".checkpoints WHERE expires_at <= statement_timestamp()`).

  `Durex.Store.Postgres` filters expired rows on read without deleting them;
  this module is invoked hourly by `GoodBase.Durex.PruneExpiredJob` so high-churn
  workers do not accumulate stale rows.
  """

  require Logger

  alias GoodBase.Durex, as: BaseDurex

  @doc "Deletes expired checkpoint rows and returns `%{\"deleted\" => count}`."
  @spec run() :: map()
  def run do
    if BaseDurex.enabled?() do
      prune_configured_repo()
    else
      %{"deleted" => 0}
    end
  end

  defp prune_configured_repo do
    pg_config = Application.get_env(:durex, Durex.Store.Postgres, [])

    case Keyword.fetch(pg_config, :repo) do
      {:ok, repo} ->
        prefix = Keyword.get(pg_config, :prefix, "durex")
        quoted_prefix = String.replace(prefix, ~s("), ~s(""))
        table = ~s("#{quoted_prefix}".checkpoints)
        sql = "DELETE FROM #{table} WHERE expires_at <= statement_timestamp()"

        %{num_rows: deleted} = repo.query!(sql, [])

        if deleted > 0 do
          Logger.info("durex prune expired deleted=#{deleted}")
        end

        %{"deleted" => deleted}

      :error ->
        %{"deleted" => 0}
    end
  end
end
