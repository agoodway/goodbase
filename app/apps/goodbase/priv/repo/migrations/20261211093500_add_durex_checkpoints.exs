defmodule GoodBase.Repo.Migrations.AddDurexCheckpoints do
  @moduledoc """
  Installs the `durex` schema and `durex.checkpoints` table via
  `Durex.Store.Postgres.Migration`.
  """
  use Ecto.Migration

  def up, do: Durex.Store.Postgres.Migration.up(version: 2)
  def down, do: Durex.Store.Postgres.Migration.down(version: 0)
end
