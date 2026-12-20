defmodule GoodBase.Runtime.Diagnostics.Enrichment.Sources do
  @moduledoc """
  Optional, lossy cache of private capture hints. Owned by the emitter, never
  used to select events. Only an authorized report can join a retained event
  to its hint. A collision, expiry or missing entry costs localization alone.
  """

  alias GoodBase.Runtime.SourceIndex

  @slots 4096
  @ttl_us 300_000_000

  @doc "Load only explicitly listed modules from the selected trusted build at startup."
  @spec prepare_manifest(SourceIndex.t()) :: map()
  def prepare_manifest(index) do
    names =
      for {name, {app, module}} <- index.modules,
          Map.has_key?(index.manifest, module),
          beam =
            Path.join([index.build_root, "lib", Atom.to_string(app), "ebin", "#{module}.beam"]),
          :code.which(module) == String.to_charlist(beam),
          Code.ensure_loaded?(module),
          do: name

    prepare(index, names)
  end

  @doc "Prepares trusted modules off the telemetry path for Emitter's :source_entries option."
  @spec prepare(SourceIndex.t(), [binary()]) :: map()
  def prepare(index, names) do
    for name <- names,
        {:ok, %{source: {:ok, %{workspace: :verified}}} = entry} <- [
          SourceIndex.lookup(index, name)
        ],
        into: %{},
        do: {entry.module, entry}
  end

  @type cache :: %{inventory: :ets.tid(), hints: :ets.tid()}

  @doc "Allocates bounded event slots only when verified entries were supplied."
  @spec new(map() | nil) :: cache() | nil
  def new(entries) when is_map(entries) and map_size(entries) > 0 do
    inventory = :ets.new(__MODULE__, [:protected, read_concurrency: true])

    for {module, entry} <- entries do
      "Elixir." <> name = Atom.to_string(module)
      :ets.insert(inventory, [{name, module}, {module, entry}])
    end

    %{inventory: inventory, hints: :ets.new(__MODULE__, [:public, write_concurrency: true])}
  end

  def new(_), do: nil

  @doc "Expires capture hints on the attachment owner's periodic clock."
  @spec expire(cache(), integer()) :: non_neg_integer()
  def expire(cache, now) do
    :ets.select_delete(cache.hints, [{{:_, :_, :"$1", :_}, [{:<, :"$1", now - @ttl_us}], [true]}])
  end

  @doc "Projects a supplied stack or callback without loading code or reading files."
  @spec capture(cache(), map(), term()) :: :ok
  def capture(cache, event, stack) do
    with {:ok, hint} <- project(cache.inventory, event, stack) do
      id = event["event_id"]
      slots = slots(id)
      inserted = Enum.any?(slots, &:ets.insert_new(cache.hints, {&1, id, event["mono_us"], hint}))
      unless inserted, do: :ets.insert(cache.hints, {hd(slots), id, event["mono_us"], hint})
    end

    :ok
  catch
    _, _ -> :ok
  end

  defp project(table, %{"kind" => "db.query"}, [_ | _] = stack) do
    entries =
      for {module, _, _, _} <- Enum.take(stack, 24),
          is_atom(module),
          [{_, entry}] <- [:ets.lookup(table, module)],
          into: %{},
          do: {module, entry}

    SourceIndex.callsite(entries, stack)
  end

  defp project(table, %{"kind" => kind, "phase" => "start", "attrs" => attrs}, _)
       when kind in ["lv.event", "lv.component_event", "lv.render"] do
    name = attrs["component"] || attrs["view"]
    event = if kind == "lv.render", do: :render, else: attrs["event"]

    with true <- name not in [nil, "other"] and event not in [nil, "other"],
         [{_, module}] <- :ets.lookup(table, name),
         [{_, entry}] <- :ets.lookup(table, module) do
      SourceIndex.callback(entry, event)
    end
  end

  defp project(_, _, _), do: nil

  @doc "Revalidates authorized hints in one bounded batch off the emitter."
  @spec resolve(cache() | nil, SourceIndex.t() | nil, [binary()]) :: map()
  def resolve(%{hints: table}, %SourceIndex{} = index, ids) do
    hints = for id <- ids, hint = lookup(table, id), do: {id, hint}

    locations = SourceIndex.verify_many(index, Enum.map(hints, &elem(&1, 1)))
    Map.new(hints, fn {id, hint} -> {id, project_location(Map.get(locations, hint, :limit))} end)
  rescue
    ArgumentError -> %{}
  end

  def resolve(_, _, _), do: %{}

  defp lookup(table, id) do
    Enum.find_value(slots(id), fn slot ->
      case :ets.lookup(table, slot) do
        [{_, ^id, _, hint}] -> hint
        _ -> nil
      end
    end)
  end

  defp slots(id) do
    start = :erlang.phash2(id, @slots)
    for offset <- 0..3, do: rem(start + offset, @slots)
  end

  defp project_location({:ok, %{workspace: :verified, path: path, line: line, kind: kind}}),
    do: %{"kind" => Atom.to_string(kind), "path" => path, "line" => line}

  defp project_location(:limit), do: "source_limit"
  defp project_location(_), do: "source_stale"
end
