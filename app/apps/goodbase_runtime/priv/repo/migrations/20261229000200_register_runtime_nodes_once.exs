defmodule GoodBase.Repo.Migrations.RegisterRuntimeNodesOnce do
  use Ecto.Migration

  # A row lives 15 seconds and every node writes its own again within five, so
  # nothing is kept. The table stays in place to preserve its grants.
  def up do
    execute("SET LOCAL lock_timeout = '250ms'")
    execute("TRUNCATE runtime_nodes")

    execute("""
    ALTER TABLE runtime_nodes
      DROP CONSTRAINT runtime_nodes_pkey,
      DROP COLUMN account_id,
      ADD PRIMARY KEY (deployment, runtime_id)
    """)
  end

  def down do
    execute("SET LOCAL lock_timeout = '250ms'")
    execute("TRUNCATE runtime_nodes")

    execute("""
    ALTER TABLE runtime_nodes
      DROP CONSTRAINT runtime_nodes_pkey,
      ADD COLUMN account_id uuid NOT NULL,
      ADD PRIMARY KEY (deployment, account_id, runtime_id)
    """)
  end
end
