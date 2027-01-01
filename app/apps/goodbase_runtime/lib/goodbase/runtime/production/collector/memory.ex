defmodule GoodBase.Runtime.Production.Collector.Memory do
  @moduledoc """
  Samples the collector and EventBuffer outside the emitter. Process memory
  excludes ref-counted binaries and ETS reports words. Count shared binaries
  once across both processes and include the staging, binding and deadline tables.
  """

  @doc "Returns recorder bytes for this writer generation, tolerating concurrent teardown."
  @spec bytes(pid(), [:ets.tid()]) :: non_neg_integer()
  def bytes(writer, tables) do
    {processes, binaries} = Enum.reduce([self(), writer], {0, %{}}, &account/2)
    words = Enum.reduce(tables, 0, &(&2 + words(&1)))
    processes + Enum.sum(Map.values(binaries)) + words * :erlang.system_info(:wordsize)
  end

  defp account(pid, {bytes, binaries} = total) do
    case Process.info(pid, [:memory, :binary]) do
      nil ->
        total

      [memory: size, binary: refs] ->
        unique = Enum.reduce(refs, binaries, fn {id, n, _}, acc -> Map.put(acc, id, n) end)
        {bytes + size, unique}
    end
  end

  defp words(table) do
    case :ets.info(table, :memory) do
      :undefined -> 0
      n -> n
    end
  end
end
