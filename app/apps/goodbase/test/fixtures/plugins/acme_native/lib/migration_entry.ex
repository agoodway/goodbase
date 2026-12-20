defmodule AcmeNative.MigrationEntry do
  @moduledoc false
  defdelegate manifest(), to: AcmeNative.Entry
  defdelegate handle(id, ctx, data, service), to: AcmeNative.Entry

  def registrations do
    AcmeNative.Entry.registrations() ++
      [
        %{
          kind: :data_migration,
          key: "backfill_labels",
          capability: nil,
          owns: false,
          revision: 1,
          options: %{module: AcmeNative.DataMigration}
        }
      ]
  end
end
