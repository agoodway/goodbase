defmodule GoodBase.Runtime.Observation.Store.Deadlines do
  @moduledoc """
  At most two frozen boundaries per session. The writer advances these before
  taking a slot, so the first post-deadline commit is still pending at seal.
  """

  alias GoodBase.Runtime.Observation.Store.{History, Ingress}

  @doc "Returns an empty schedule of session close and seal times."
  def new, do: %{next: nil, sessions: %{}}

  @doc "Captures history bounds, pending public rows and loss counters at the given time."
  def snapshot(handle, now) do
    Map.merge(History.bounds(), %{
      mono_us: now,
      pending: :ets.select_count(handle.slots, [{{:_, {:_, :_, nil}}, [], [true]}]),
      losses: Ingress.losses(handle)
    })
  end

  @doc """
  Freezes due checkpoints in time order and removes sessions five minutes after seal.
  The writer must advance deadlines before taking the next staged row.
  """
  def advance(%{next: next} = deadlines, _, now) when next == nil or next > now, do: deadlines

  def advance(deadlines, handle, now) do
    sessions =
      Map.reject(deadlines.sessions, fn {_, session} -> session.seal + 300_000_000 <= now end)

    times =
      for {_, session} <- sessions,
          {at, nil} <- [{session.close, session.stop}, {session.seal, session.final}],
          at <= now,
          do: at

    snapshots =
      times
      |> Enum.uniq()
      |> Enum.sort()
      |> Map.new(fn at ->
        History.sweep(at)
        {at, snapshot(handle, at)}
      end)

    sessions
    |> Map.new(fn {ref, session} ->
      stop = session.stop || snapshots[session.close]
      final = session.final || snapshots[session.seal]
      {ref, %{session | stop: stop, final: final}}
    end)
    |> index()
  end

  defp index(sessions) do
    next = Enum.reduce(sessions, nil, fn {_, session}, acc -> min(acc, due(session)) end)
    %{sessions: sessions, next: next}
  end

  defp due(%{stop: nil} = session), do: session.close
  defp due(%{final: nil} = session), do: session.seal
  defp due(session), do: session.seal + 300_000_000

  @doc """
  Reserves close and seal times using TTL and grace in microseconds.
  Returns the opening checkpoint and a reference on success. The limit is 64 sessions.
  """
  def schedule(%{sessions: sessions} = deadlines, _, _, _) when map_size(sessions) >= 64,
    do: {{:error, :capacity}, deadlines}

  def schedule(deadlines, opening, ttl, grace) do
    ref = make_ref()
    close = opening.mono_us + ttl
    session = %{scheduled: true, close: close, seal: close + grace, stop: nil, final: nil}
    {{:ok, opening, ref}, index(Map.put(deadlines.sessions, ref, session))}
  end

  @doc """
  Freezes the first stop checkpoint and starts grace from that time.
  Repeated calls return the original checkpoint, including a stop triggered by expiry.
  """
  def close(deadlines, ref, checkpoint) do
    case deadlines.sessions[ref] do
      nil ->
        {{:error, :checkpoint_lost}, deadlines}

      %{stop: nil} = session ->
        grace = session.seal - session.close
        at = checkpoint.mono_us
        final = if grace == 0, do: checkpoint

        updated = %{
          session
          | scheduled: false,
            close: at,
            seal: at + grace,
            stop: checkpoint,
            final: final
        }

        {{:ok, checkpoint}, index(Map.put(deadlines.sessions, ref, updated))}

      session ->
        {{:ok, session.stop}, deadlines}
    end
  end

  @doc "Drops the schedule and any frozen checkpoints for the reference."
  def cancel(deadlines, ref), do: index(Map.delete(deadlines.sessions, ref))

  @doc """
  Returns a due checkpoint or reconstructs it from retained commit times.
  Reconstructed pending and loss counts are upper estimates.
  """
  def at(deadlines, handle, at, now) when at <= now do
    Enum.find_value(deadlines.sessions, fn
      {_, %{scheduled: false, close: ^at}} -> nil
      {_, %{seal: ^at, final: final}} -> final
      {_, %{close: ^at, stop: stop}} -> stop
      _ -> nil
    end) || recover(handle, at)
  end

  def at(_, _, _, _), do: {:error, :not_due}

  defp recover(handle, at) do
    with {:ok, seq} <- History.before(at) do
      current = snapshot(handle, at)
      pending = min(512, current.pending + current.latest_seq - seq)
      %{current | latest_seq: seq, pending: pending}
    end
  end
end
