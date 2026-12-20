defmodule AcmeNative.DataMigration do
  @moduledoc false
  use GoodBase.DataMigration, owner: "acme.native", version: 1, phase: :post_deploy

  @impl true
  def run_batch(_, _, _) do
    %{num_rows: 1} =
      GoodBase.Repo.query!("INSERT INTO acme_native.schema_version (id) VALUES (1)")

    {:done, 1}
  end
end
