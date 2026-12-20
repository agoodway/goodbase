defmodule GoodBase.DataMigration.PluginSource do
  @moduledoc """
  Combines host migrations with installation-wide native plugin registrations.
  Admission grants no account capabilities. Account work still requires a
  scoped authorization check. Only compiled metadata is read during discovery.
  """
  alias GoodBase.DataMigration.{Catalog, Definition}
  alias GoodBase.Plugins.Registration

  @doc "Checks the compiled declaration against its admitted plugin identity."
  @spec validate!(Registration.t()) :: :ok
  def validate!(%Registration{plugin_id: owner, options: %{module: module}}) do
    case function_exported?(module, :__data_migration__, 0) && module.__data_migration__() do
      %Definition{owner: ^owner, module: ^module} = definition -> Definition.validate!(definition)
      _ -> raise ArgumentError, "invalid plugin migration owner or module"
    end
  end

  @doc "Checks the complete dependency graph before publishing a candidate."
  @spec validate_catalog!(GoodBase.Plugins.Catalog.t()) :: :ok
  def validate_catalog!(catalog) do
    build!(catalog)
    :ok
  end

  @doc "Returns the ordered execution plan and its database-independent release digest."
  @spec build!(GoodBase.Plugins.Catalog.t(), [Catalog.source()]) :: %{
          definitions: [Definition.t()],
          digest: String.t()
        }
  def build!(catalog, host \\ Catalog.sources()) do
    rows = Registration.list(catalog, :data_migration)
    sources = for r <- rows, do: {r.plugin_id, r.options.module}
    definitions = Catalog.plan!(host ++ sources)
    revisions = Enum.sort(for r <- rows, do: {r.plugin_id, r.key, r.options.module, r.revision})

    checksums =
      Enum.sort(for d <- definitions, do: {d.owner, d.version, d.checksum, d.desired_digest})

    %{definitions: definitions, digest: Definition.digest({checksums, revisions})}
  end
end
