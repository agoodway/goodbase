defmodule GoodBase.Runtime.Observation.Reader do
  @moduledoc """
  Single-pass sealed history for trusted in-process analysis. Charge every
  examined sequence, including excluded rows, against the caller's allowance.
  Rows can contain private equality evidence. Never serialize them, and pass
  equality permission separately to the reducer. Call check/2 after analysis.
  """

  alias GoodBase.Runtime.Observation.{Cut, CutContract, Cuts, Event, Revision, Store}

  @type snapshot :: %{
          revision: Revision.t(),
          rows: [Event.t()],
          examined: non_neg_integer(),
          scan_limit: boolean()
        }

  @doc "Pins the current or expected revision and reads its retained members in commit order."
  @spec read(CutContract.context(), binary(), binary() | nil, non_neg_integer()) ::
          {:ok, snapshot()} | {:error, atom()}
  def read(ctx, id, expected, limit) when is_integer(limit) and limit >= 0 do
    with {:ok, pin} <- sealed(ctx, id, expected) do
      first = if pin.missing, do: elem(pin.missing, 1), else: pin.cut.bounds.after_seq
      last = pin.cut.bounds.through_seq
      through = min(last, first + min(limit, 10_000))

      with {:ok, rows} <- scan(ctx, pin, first, through, []),
           :ok <- check(ctx, pin) do
        {:ok, %{revision: pin, rows: rows, examined: through - first, scan_limit: through < last}}
      end
    end
  end

  def read(_, _, _, _), do: {:error, :invalid_limit}

  @doc "Rejects expired, superseded or no longer accessible evidence."
  @spec check(CutContract.context(), Revision.t()) :: :ok | {:error, atom()}
  def check(ctx, %Revision{} = pin) do
    case sealed(ctx, pin.cut.observation_id, pin.id) do
      {:ok, ^pin} -> :ok
      {:ok, _} -> {:error, :snapshot_changed}
      error -> error
    end
  end

  defp sealed(ctx, id, expected) do
    Cuts.sealed_cut(ctx, id, expected)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :recorder_restarted}
  end

  defp scan(_, _, last, last, acc), do: {:ok, Enum.reverse(acc)}

  defp scan(ctx, pin, pos, last, acc) do
    query = %{
      epoch: pin.cut.epoch,
      after_seq: pos,
      through_seq: last,
      limit: min(500, last - pos)
    }

    with {:ok, batch} <- Store.scan(query),
         :ok <- Revision.check(pin, pin, batch.evicted_through),
         true <- batch.examined_through > pos,
         :ok <- recheck(ctx, pin, batch.examined_through, last) do
      kept = for row <- batch.rows, match?({:ok, _}, Cut.project(pin.cut, row)), do: row
      scan(ctx, pin, batch.examined_through, last, Enum.reverse(kept, acc))
    else
      false -> {:error, :snapshot_changed}
      error -> error
    end
  end

  defp recheck(_, _, last, last), do: :ok
  defp recheck(ctx, pin, _, _), do: check(ctx, pin)
end
