defmodule GoodBase.Runtime.Contract.Features do
  @moduledoc """
  Closed groups of local operations. Only trusted generation startup binds
  modules. An incomplete group makes the generation unavailable.
  """

  alias GoodBase.Runtime.Contract.{Fields, Frame, Request}

  @groups %{
    "history.v1" => ~w(history.status history.page history.get history.context),
    "observation.v1" =>
      ~w(observe.status observe.start observe.get observe.stop observe.events observe.recent),
    "diagnostics.v1" => ~w(diagnose),
    "verification.v1" => ~w(verify.sample),
    "trace.v1" => ~w(trace.plan trace.start trace.status trace.stop trace.read)
  }

  @doc "Verify each binding and build the immutable per-generation operation index."
  def bind(entries) do
    with true <- Fields.list?(entries, map_size(@groups), &complete?/1),
         ids = Enum.map(entries, &elem(&1, 0)),
         true <- Enum.uniq(ids) == ids do
      {:ok,
       for({id, mod} <- entries, op <- Map.fetch!(@groups, id), into: %{}, do: {op, {id, mod}})}
    else
      _ -> {:error, :invalid_registry}
    end
  end

  defp complete?({id, mod}) when is_map_key(@groups, id) and is_atom(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :operations, 0) and
      function_exported?(mod, :normalize, 2) and function_exported?(mod, :valid?, 2) and
      function_exported?(mod, :handle, 3) and
      Enum.sort(mod.operations()) == Enum.sort(@groups[id])
  end

  defp complete?(_), do: false

  @doc "Fixed public descriptors for granted capabilities."
  def capabilities(grants) do
    for id <- Enum.sort(grants) do
      %{
        "id" => id,
        "enabled" => true,
        "reason" => nil,
        "max_bytes" => Frame.limit(:response),
        "max_ms" => 1000
      }
    end
  end

  @doc "Check that the advertised groups and supported operations agree."
  def advertised?(%{"capabilities" => caps, "operations" => ops}) do
    with true <- Fields.list?(caps, map_size(@groups) + 1, &known?/1),
         ids = Enum.map(caps, & &1["id"]),
         true <- "inspection.v1" in ids and caps == capabilities(Enum.uniq(ids)),
         expected = Request.operations() ++ Enum.flat_map(ids, &Map.get(@groups, &1, [])),
         true <- Fields.list?(ops, length(expected), &is_binary/1) do
      Enum.sort(ops) == Enum.sort(expected)
    else
      _ -> false
    end
  end

  def advertised?(_), do: false

  defp known?(%{"id" => id}), do: id == "inspection.v1" or is_map_key(@groups, id)
  defp known?(_), do: false
end
