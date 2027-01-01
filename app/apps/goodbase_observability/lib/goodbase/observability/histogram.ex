defmodule GoodBase.Observability.Histogram do
  @moduledoc "Layout 1 latency histogram, with inclusive microsecond bounds."

  @bounds for scale <- [1, 10, 100, 1_000, 10_000, 100_000],
              base <- [100, 125, 160, 200, 250, 315, 400, 500, 630, 800],
              do: base * scale

  @doc "Returns the zero-based bin index, including bin 60 for durations over 80 seconds."
  @spec index(non_neg_integer()) :: 0..60
  def index(duration_us) when is_integer(duration_us) and duration_us >= 0 do
    Enum.find_index(@bounds, &(duration_us <= &1)) || 60
  end

  @doc "Returns the finite upper bound in microseconds or an explicit overflow marker."
  @spec bound(0..60) :: pos_integer() | :over_80s
  def bound(60), do: :over_80s
  def bound(index) when index in 0..59, do: Enum.at(@bounds, index)
end
