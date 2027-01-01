defmodule GoodBase.Observability.Migrations.ScopeInvalidations do
  use Ecto.Migration

  @installation "00000000-0000-0000-0000-000000000000"

  def change do
    alter table(:invalidations) do
      add(:reason, :text, null: false, default: "loss")
    end

    create(
      constraint(:collectors, :collector_identity, check: "collector_id <> '#{@installation}'")
    )

    create(
      constraint(:invalidations, :invalidation_scope,
        check: """
        (collector_id = '#{@installation}' AND reason IN ('restore', 'cutover', 'outage')) OR
        (collector_id <> '#{@installation}' AND reason IN ('loss', 'outage'))
        """
      )
    )
  end
end
