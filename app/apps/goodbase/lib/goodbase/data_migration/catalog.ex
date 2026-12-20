defmodule GoodBase.DataMigration.Catalog do
  @moduledoc """
  Database-free discovery. Host configuration is a keyword list such as
  `[backfill: {"demo", Demo.Backfill}, disabled: false]`. Admitted providers
  append trusted owner/module tuples to `sources/0` before calling `plan!/1`.
  The optional third element is desired state, never executable code.
  """
  alias GoodBase.DataMigration.Definition
  @type source :: {String.t(), module()} | {String.t(), module(), term()}

  @doc "Reads enabled host registrations."
  @spec sources() :: [source()]
  def sources do
    config = Application.get_env(:goodbase, :extra_data_migrations, [])

    unless Keyword.keyword?(config),
      do: raise(ArgumentError, "expected keyword migration sources")

    for {_, source} <- config, source != false, do: source
  end

  @doc "Validates host configuration without consulting the migration ledger."
  @spec validate!() :: :ok
  def validate! do
    plan!(sources())
    :ok
  end

  @doc "Validates all admitted definitions and sorts by phase and dependency, breaking ties by identity."
  @spec plan!([source()]) :: [Definition.t()]
  def plan!(sources) do
    index =
      Enum.reduce(sources, %{}, fn source, acc ->
        d = resolve!(source)
        if Map.has_key?(acc, id(d)), do: raise(ArgumentError, "duplicate migration identity")
        Map.put(acc, id(d), d)
      end)

    for {_, d} <- index, dep <- d.dependencies do
      prerequisite = Map.get(index, dep) || raise(ArgumentError, "unknown migration dependency")

      if Definition.rank(prerequisite.phase) > Definition.rank(d.phase),
        do: raise(ArgumentError, "later phase prerequisite")
    end

    index
    |> Map.values()
    |> Enum.sort_by(&{Definition.rank(&1.phase), id(&1)})
    |> order(%{}, [])
  end

  defp resolve!({owner, module, desired}), do: resolve(owner, module, Definition.digest(desired))
  defp resolve!({owner, module}), do: resolve(owner, module, nil)
  defp resolve!(_), do: raise(ArgumentError, "invalid migration source")

  defp resolve(owner, module, digest) do
    unless is_atom(module) and Code.ensure_loaded?(module) and
             function_exported?(module, :__data_migration__, 0),
           do: raise(ArgumentError, "unregistered migration module")

    case module.__data_migration__() do
      %Definition{owner: ^owner, module: ^module} = d ->
        Definition.validate!(d)

        if d.policy == :on_change and is_nil(digest),
          do: raise(ArgumentError, "missing desired state")

        %{d | desired_digest: digest}

      _ ->
        raise ArgumentError, "invalid migration owner or module"
    end
  end

  defp id(d), do: {d.owner, d.version}
  defp order([], _, acc), do: Enum.reverse(acc)

  defp order([first | _] = remaining, seen, acc) do
    next =
      Enum.find(remaining, fn d ->
        d.phase == first.phase and Enum.all?(d.dependencies, &Map.has_key?(seen, &1))
      end) || raise(ArgumentError, "migration dependency cycle")

    order(List.delete(remaining, next), Map.put(seen, id(next), true), [next | acc])
  end

  @doc "Checks stored checksums and unresolved owners. Supply only audited resolutions."
  @spec validate_history!(
          [Definition.t()],
          [map()],
          [String.t() | {String.t(), pos_integer()}],
          keyword()
        ) :: :ok
  def validate_history!(plan, stored, pending, resolutions \\ []) do
    planned = Map.new(plan, &{id(&1), &1})
    Enum.each(stored, &check_stored_checksum!(planned, &1))

    active = MapSet.new(plan, & &1.owner)
    retired = Keyword.get(resolutions, :retired, [])
    transfers = Keyword.get(resolutions, :transferred, %{})

    Enum.each(pending, &check_pending_owner!(&1, planned, active, retired, transfers))

    :ok
  end

  defp check_stored_checksum!(planned, old) do
    case Map.get(planned, id(old)) do
      nil -> :ok
      %{policy: :per_release} -> :ok
      %{checksum: checksum} when checksum == old.checksum -> :ok
      _ -> raise ArgumentError, "migration checksum changed; use a new version"
    end
  end

  defp check_pending_owner!(key, planned, active, retired, transfers) do
    available? =
      case key do
        {_, _} -> Map.has_key?(planned, key)
        owner -> owner in active
      end

    unless available? or key in retired or Map.get(transfers, key) in active,
      do: raise(ArgumentError, "removed migration owner has unfinished work")
  end
end
