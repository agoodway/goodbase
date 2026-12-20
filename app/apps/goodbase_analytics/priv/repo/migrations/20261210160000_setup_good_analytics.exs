defmodule GoodBase.Repo.Migrations.SetupGoodAnalytics do
  @moduledoc """
  Creates GoodAnalytics' tables in the `good_analytics` schema. The SQL lives
  in the library; a later library version that changes the schema needs a new
  migration that calls `GoodAnalytics.Migration.up/0` again.
  """
  use Ecto.Migration

  def up do
    GoodAnalytics.Migration.up()
    # Migration.up/0 queues its DDL; the partitions need the schema now.
    flush()
    GoodAnalytics.PartitionManager.ensure_initial_partitions()
  end

  def down, do: GoodAnalytics.Migration.down()
end
