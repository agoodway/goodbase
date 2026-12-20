defmodule GoodBase.Hooks.RuleEngine.Lineage do
  @moduledoc false
  alias GoodBase.Hooks.Schema

  @doc "Checks the bounded sequence of distinct rule frames ending at the expected rule."
  def valid?(frames, id) do
    length(frames) in 1..4 and Enum.all?(frames, &frame?/1) and
      List.last(frames)["rule"] == id and Enum.uniq_by(frames, & &1["rule"]) == frames
  end

  defp frame?(%{"rule" => id, "invocation" => ref} = frame),
    do: map_size(frame) == 2 and Schema.uuid?(id) and Schema.uuid?(ref)

  defp frame?(_), do: false

  @doc "Allocates a child invocation unless it would create a cycle or exceed the dispatch limits."
  def push(id) do
    {frames, count} = Process.get(__MODULE__, {[], 0})

    cond do
      Enum.any?(frames, &(&1["rule"] == id)) or length(frames) >= 4 ->
        {:error, :cycle}

      count >= 8 ->
        {:error, :child_limit}

      true ->
        if frames != [], do: Process.put(__MODULE__, {frames, count + 1})
        {:ok, frames ++ [%{"rule" => id, "invocation" => Ecto.UUID.generate()}]}
    end
  end

  @doc "Installs the lineage for synchronous nested calls and restores the previous process state."
  def within(frames, fun) do
    previous = Process.put(__MODULE__, {frames, 0})

    try do
      fun.()
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end
end
