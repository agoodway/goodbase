defmodule GoodBase.Repo.Migrations.UpdateGoodAnalyticsV16 do
  @moduledoc """
  GoodAnalytics V16: the unique index on a visitor's `person_external_id`
  leaves out merged visitors, and identities that merges left on merged rows
  move to their survivors. It locks `good_analytics.ga_visitors` while it
  runs. A database the setup migration created at V16 already has it, and
  this does nothing.
  """
  use Ecto.Migration

  def up, do: GoodAnalytics.Migration.up(version: 16)
  def down, do: GoodAnalytics.Migration.down(version: 15)
end
