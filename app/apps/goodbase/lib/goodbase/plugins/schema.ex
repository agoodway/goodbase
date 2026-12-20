defmodule GoodBase.Plugins.Schema do
  @moduledoc "Strict PostgreSQL tracking checks for generated wrappers and activation."
  require Logger

  @doc "Global plugin DDL must be tracked by the unprefixed host ledger."
  @spec assert_global!(String.t() | nil) :: :ok
  def assert_global!(nil), do: :ok
  def assert_global!(_), do: raise("plugin migrations do not support a tenant prefix")

  @doc "Requires absence at zero and an exact ordinary tracking table comment otherwise."
  @spec assert_version!(module(), String.t(), String.t(), 0..99) :: :ok
  def assert_version!(repo, prefix, label, version) when version in 0..99 do
    result =
      repo.query!(
        """
        SELECT c.relkind::text, pg_catalog.obj_description(c.oid, 'pg_class')
        FROM pg_catalog.pg_namespace n
        LEFT JOIN pg_catalog.pg_class c ON c.relnamespace=n.oid AND c.relname='schema_version'
        WHERE n.nspname=$1
        """,
        [prefix]
      )

    expected = if version == 0, do: [], else: [["r", "#{label} version=#{version}"]]

    unless result.rows == expected,
      do: raise("plugin schema #{prefix} expected version #{version}")

    :ok
  end

  @doc "Fails closed when tracking cannot be verified."
  @spec ready?(module(), map()) :: boolean()
  def ready?(_, %{schema: nil}), do: true

  def ready?(repo, %{schema: s}) do
    assert_version!(repo, s.prefix, s.label, s.target)
    true
  catch
    _, _ ->
      Logger.warning("plugin schema unavailable or mismatched: #{s.prefix}")
      false
  end
end
