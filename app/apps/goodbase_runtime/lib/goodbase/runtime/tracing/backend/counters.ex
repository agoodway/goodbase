defmodule GoodBase.Runtime.Tracing.Backend.Counters do
  @moduledoc false

  @cutoff 1
  @accepted 2
  @peak 3

  @doc "Allocate capture counters shared by the collector and its guard."
  def new(deadline) do
    ref = :atomics.new(3, signed: true)
    set_cutoff(ref, deadline)
    ref
  end

  @doc "Return the exclusive capture deadline in native time."
  def cutoff(ref), do: :atomics.get(ref, @cutoff)

  @doc "Stop accepting calls from the given native timestamp."
  def set_cutoff(ref, time), do: :atomics.put(ref, @cutoff, time)

  @doc "Count an accepted call and return its trace sequence."
  def accept(ref), do: :atomics.add_get(ref, @accepted, 1)

  @doc "Return the accepted count even if the collector has exited."
  def accepted(ref), do: :atomics.get(ref, @accepted)

  @doc "Track the collector's largest sampled mailbox size."
  def sample(ref, size) do
    if size > peak(ref), do: :atomics.put(ref, @peak, size)
  end

  @doc "Return the largest observed mailbox size."
  def peak(ref), do: :atomics.get(ref, @peak)
end
