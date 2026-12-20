defmodule GoodBase.Runtime.Observation.Attachments.Run do
  @moduledoc false

  alias GoodBase.Runtime.Observation.Attachments.Credits
  alias GoodBase.Runtime.Observation.Schema

  @limit 16 * 1024

  @doc """
  Checks the local owner, target IDs, duration, definitions and JSON header.
  Returns `{:error, :fenced}` if the request fails validation.
  """
  def validate(
        %{
          duration_ms: ms,
          owner: pid,
          definitions: definitions,
          header: header,
          request_digest: <<_::256>>,
          process_id: _,
          view_id: _
        } = request
      )
      when map_size(request) == 8 and ms in 100..15_000 and is_pid(pid) and node(pid) == node() and
             map_size(definitions) in 1..16 and byte_size(header) <= @limit do
    validate_fields(request)
  end

  def validate(_), do: {:error, :fenced}

  defp validate_fields(
         %{
           process_id: process,
           view_id: view,
           owner: pid,
           definitions: definitions,
           header: header
         } = request
       ) do
    if Schema.id?(process, "pr_") and (is_nil(view) or Schema.id?(view, "lv_")) and
         Process.alive?(pid) and Enum.all?(definitions, &definition?/1) and
         size(request) + 2 <= @limit and json?(header), do: :ok, else: {:error, :fenced}
  end

  defp definition?({key, label}) when byte_size(key) in 2..3 and byte_size(label) in 1..256,
    do: Regex.match?(~r/\Ad([1-9]|1[0-6])\z/, key) and String.valid?(label)

  defp definition?(_), do: false

  defp size(run), do: byte_size(run.header) + byte_size(Jason.encode!(run.definitions))
  defp json?(data), do: match?({:ok, value} when is_map(value), Jason.decode(data))

  @doc "Creates a lease for a validated request. The caller monitors the trace owner."
  def new(handle, session, request, principal, now) do
    lease = %{
      runtime_id: session.cut.runtime_id,
      epoch: handle.epoch,
      observation_id: session.cut.observation_id,
      trace_id: Credits.id("tr_"),
      token: make_ref(),
      expires_us: now + request.duration_ms * 1000,
      anchor_utc: handle.anchor_utc,
      origin_native: handle.origin_native,
      credits: 64
    }

    %{
      lease: lease,
      trace_id: lease.trace_id,
      emitter: Credits.id("em_"),
      principal: principal,
      owner: request.owner,
      monitor: Process.monitor(request.owner),
      process_id: :binary.copy(request.process_id),
      view_id: request.view_id && :binary.copy(request.view_id),
      definitions:
        Map.new(request.definitions, fn {k, v} -> {:binary.copy(k), :binary.copy(v)} end),
      header: :binary.copy(request.header),
      reserved: now,
      active: nil,
      disarmed: nil,
      terminal: nil,
      close: session.expires_us,
      seal: session.expires_us + session.grace_ms * 1000,
      prefix: :atomics.new(1, []),
      bytes: 0,
      committed: %{},
      pending: %{},
      batches: []
    }
  end

  @doc """
  Stages consecutive points with at most 64 outstanding. Keep the returned run even
  on error because earlier points may have been staged. A `:wait` reply defers the
  caller's response until reconciliation.
  """
  def append(run, handle, points, deadline, now, from) do
    cond do
      is_nil(run.active) or run.terminal != nil ->
        {{:error, :fenced}, run}

      deadline <= now or map_size(run.pending) + length(points) > 64 ->
        {{:error, :sink_backpressure}, run}

      true ->
        until = min(deadline, run.lease.expires_us)

        case stage(run, handle, points, until, now) do
          {:ok, next} -> wait(next, points, until, from)
          error -> error
        end
    end
  end

  defp stage(run, _, [], _, _), do: {:ok, run}

  defp stage(run, handle, [point | rest], deadline, now) do
    case accept(run, handle, point, deadline, now) do
      {:ok, next} -> stage(next, handle, rest, deadline, now)
      error -> {error, run}
    end
  end

  defp accept(run, handle, %{trace_seq: n, mono_us: at, definition_id: id} = point, deadline, now)
       when map_size(point) == 3 and n in 1..500 and is_integer(at) and at >= run.active and
              at <= now and at < run.close and is_map_key(run.definitions, id) do
    enqueue(run, handle, point, deadline)
  end

  defp accept(_, _, _, _, _), do: {:error, :fenced}

  defp enqueue(run, handle, %{trace_seq: n, definition_id: id} = point, deadline) do
    cond do
      Map.has_key?(run.committed, n) ->
        if run.committed[n].point == point, do: {:ok, run}, else: {:error, :fenced}

      Map.has_key?(run.pending, n) ->
        {:error, :busy}

      n != map_size(run.committed) + map_size(run.pending) + 1 ->
        {:error, :fenced}

      true ->
        with {:ok, entry} <-
               Credits.stage(handle, run, %{point | definition_id: :binary.copy(id)}, deadline) do
          {:ok,
           %{
             run
             | pending: Map.put(run.pending, n, Map.put(entry, :deadline, deadline)),
               bytes: run.bytes + entry.bytes
           }}
        end
    end
  end

  defp wait(run, points, deadline, from) do
    batch = %{seqs: Enum.map(points, & &1.trace_seq), deadline: deadline, from: from}

    case receipt(run, batch) do
      :pending -> {:wait, %{run | batches: [batch | run.batches]}}
      reply -> {reply, run}
    end
  end

  defp receipt(run, batch) do
    cond do
      Enum.all?(batch.seqs, &Map.has_key?(run.committed, &1)) ->
        {:ok, Enum.map(batch.seqs, &run.committed[&1].ack)}

      Enum.any?(
        batch.seqs,
        &(not Map.has_key?(run.committed, &1) and not Map.has_key?(run.pending, &1))
      ) ->
        {:error, :fenced}

      true ->
        :pending
    end
  end

  @doc """
  Collects writer results, cancels overdue points where possible and replies to
  completed or expired batches. Returns the run with unresolved writes still pending.
  """
  def reconcile(run, now, cancel \\ false) do
    run =
      Enum.reduce(Enum.sort(run.pending, :desc), run, fn {n, entry}, acc ->
        settle(acc, n, entry, cancel or now >= entry.deadline or run.terminal != nil)
      end)

    remaining =
      Enum.filter(run.batches, fn batch ->
        case receipt(run, batch) do
          :pending when now < batch.deadline ->
            true

          :pending ->
            GenServer.reply(batch.from, {:error, :sink_backpressure})
            false

          reply ->
            GenServer.reply(batch.from, reply)
            false
        end
      end)

    %{run | batches: remaining}
  end

  defp settle(run, n, entry, cancel?) do
    case Credits.result(entry, cancel?) do
      :pending ->
        run

      :rejected ->
        Credits.release(entry.ref)
        %{run | pending: Map.delete(run.pending, n), bytes: run.bytes - entry.bytes}

      {:ok, ack} ->
        Credits.release(entry.ref)

        %{
          run
          | pending: Map.delete(run.pending, n),
            committed: Map.put(run.committed, n, %{point: entry.point, ack: ack})
        }
    end
  end

  @doc """
  Records the first valid terminal summary and returns it on retries.
  Refuses a stale cutoff, cancels unclaimed credits and signals when the manager must recount.
  """
  def finish(%{terminal: terminal} = run, _, _) when terminal != nil, do: {{:ok, terminal}, run}

  def finish(
        run,
        %{
          state: state,
          cutoff_us: _,
          disarmed_us: _,
          unknown_tail: unknown,
          summary: data
        } = terminal,
        now
      )
      when map_size(terminal) == 5 and state in [:stopped, :failed, :interrupted] and
             is_boolean(unknown) and byte_size(data) <= @limit do
    finalize(run, terminal, now)
  end

  def finish(run, _, _), do: {{:error, :fenced}, run}

  defp finalize(%{close: close} = run, %{cutoff_us: cutoff}, now)
       when is_integer(cutoff) and cutoff > close and cutoff <= now,
       do: {{:error, {:closing, close}}, run}

  defp finalize(%{pending: pending} = run, _, now) when map_size(pending) > 0,
    do: {{:error, :busy}, reconcile(run, now, true)}

  defp finalize(run, %{cutoff_us: cutoff, disarmed_us: disarmed, summary: data} = terminal, now) do
    start = run.active || run.reserved

    if time?(cutoff, start, min(now, run.close)) and time?(disarmed, cutoff || start, now) and
         size(run) + byte_size(data) <= @limit and json?(data) do
      Process.demonitor(run.monitor, [:flush])
      terminal = %{terminal | summary: :binary.copy(data)}
      {{:ok, terminal}, %{run | terminal: terminal, disarmed: disarmed}}
    else
      {{:error, :fenced}, run}
    end
  end

  defp time?(nil, _, _), do: true
  defp time?(time, lower, upper), do: is_integer(time) and time >= lower and time <= upper

  @doc "Marks an unfinished trace as interrupted with an unknown tail and notifies its owner."
  def interrupt(%{terminal: nil} = run) do
    Process.demonitor(run.monitor, [:flush])
    send(run.owner, {:observation_interrupted, run.lease.token})

    %{
      run
      | terminal: %{
          state: :interrupted,
          cutoff_us: nil,
          disarmed_us: nil,
          unknown_tail: true,
          summary: "{}"
        }
    }
  end

  def interrupt(run), do: run
end
