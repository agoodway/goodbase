defmodule GoodBase.Runtime.Observation.Cuts.Pages do
  @moduledoc """
  Stateless authenticated traversals. Only the current call's rows are held.
  Reserve both maximum tokens plus 4 KiB for the envelope and projection
  fields beyond the measured cut. RECORD must enforce the final frame limit.
  """

  alias GoodBase.Runtime.Observation.{Cut, CutContract, Revision, Schema}
  alias GoodBase.Runtime.Observation.Cuts.{Coverage, Reconcile, Session}

  @families [:all, :http, :lv, :domain, :job, :db, :async, :render, :equality]
  @losses [
    :ingress_busy,
    :oversize,
    :projection,
    :context_lost,
    :mapping_lost,
    :handler_down,
    :pending_ingress,
    :root_start_missing,
    :open_span,
    :parent_missing,
    :reconciliation_incomplete,
    :enqueue_unknown,
    :source_disabled,
    :prehistory_unknown
  ]
  @keys for family <- @families, loss <- @losses, do: {family, loss}
  @indices @keys |> Enum.with_index() |> Map.new()

  @doc "Reads a window of recent history in milliseconds and flags the missing baseline for losses."
  @spec recent(map(), integer(), CutContract.query(), map()) :: tuple()
  def recent(state, since, query, now) do
    from = max(0, now.mono_us - since * 1000)

    with {:ok, lower} <- lower(state, from, query.traversal) do
      bounds = %{
        open_us: from,
        after_seq: lower,
        through_seq: now.latest_seq,
        stop_seq: now.latest_seq,
        close_us: now.mono_us + 1,
        seal_us: now.mono_us + 1
      }

      cut = %Cut{
        runtime_id: state.runtime_id,
        epoch: state.epoch,
        observation_id: "recent:" <> Integer.to_string(since),
        selector: :window,
        match: :window,
        state: :sealed,
        bounds: bounds,
        coverage: Coverage.new(state.enabled)
      }

      cut = Coverage.trace(cut, state, bounds.seal_us)
      missing = Revision.missing(bounds, now.evicted_through)
      gap = Coverage.gap(:all, :prehistory_unknown, :node, :unknown, nil)
      session = %{cut: Coverage.update(cut, [gap], missing), missing: missing, revision: nil}
      read(state, session, query, now)
    end
  end

  defp lower(state, from, :first) when from > 0 do
    case Session.checkpoint_at(state, from) do
      %{latest_seq: seq} -> {:ok, seq}
      {:error, :checkpoint_lost} -> {:ok, 0}
      error -> error
    end
  end

  defp lower(_, _, _), do: {:ok, 0}

  @typep snapshot :: %{
           optional(atom()) => term(),
           cut: Cut.t(),
           missing: Revision.prefix(),
           revision: binary() | nil
         }
  @doc "Reads up to 2,000 rows. Follow `next_cursor` even when the page contains no matching events."
  @spec read(map(), snapshot(), CutContract.query(), map()) ::
          {:ok, CutContract.page()} | CutContract.error()
  def read(state, session, query, now) do
    with :ok <- validate(query),
         key = key(state, session.cut, query),
         {:ok, pin, position} <- pin(query.traversal, key, session, now),
         :ok <- retained(pin, now.evicted_through),
         {:ok, batch} <- scan(state, pin, position),
         :ok <- retained(pin, batch.evicted_through) do
      page = select(pin, query, batch, position, key)

      with %{epoch: _} = current <- Session.checkpoint(state),
           :ok <- fresh(pin, current),
           :ok <- retained(pin, current.evicted_through),
           do: {:ok, page}
    end
  end

  defp validate(%{kind: kind, root_id: root, limit: limit, traversal: _} = query)
       when map_size(query) == 4 and limit in 1..200 do
    if (is_nil(kind) or Reconcile.kind?(kind)) and (is_nil(root) or Schema.id?(root, "root_")),
      do: :ok,
      else: {:error, :invalid_cursor}
  end

  defp validate(_), do: {:error, :invalid_cursor}

  defp key(state, cut, query) do
    binding =
      {state.principal, cut.runtime_id, cut.epoch, cut.observation_id, query.kind, query.root_id,
       query.limit}

    :crypto.mac(:hmac, :sha256, state.secret, :erlang.term_to_binary(binding))
  end

  defp pin(:first, _, session, now) do
    ttl = now.mono_us + 60_000_000
    deadline = session.cut.bounds.seal_us
    expiry = if deadline, do: min(ttl, deadline + 300_000_000), else: ttl

    pin =
      session
      |> Map.take([:cut, :missing, :revision])
      |> Map.put(:expiry, expiry)

    {:ok, pin, first(pin)}
  end

  defp pin({type, token}, key, session, now)
       when type in [:cursor, :snapshot] and byte_size(token) <= 2048 do
    with {:ok, <<epoch::binary-size(35), signature::binary-size(32), data::binary>> = raw} <-
           Base.url_decode64(token, padding: false),
         true <- Base.url_encode64(raw, padding: false) == token,
         :ok <- token_epoch(epoch, session.cut.epoch),
         true <- :crypto.hash_equals(signature, :crypto.mac(:hmac, :sha256, key, data)),
         {^type, position, expiry, state, match, bounds, missing, revision, losses, trace} <-
           Plug.Crypto.non_executable_binary_to_term(data, [:safe]) do
      match = if match == :claimed, do: session.cut.match, else: match
      cut = %{session.cut | state: state, match: match, bounds: bounds}
      cut = %{cut | coverage: %{cut.coverage | trace: trace}}
      gaps = if state == :sealed, do: cut.coverage.gaps, else: unpack(losses, bounds)

      pin = %{
        cut: Coverage.update(cut, gaps, missing),
        missing: missing,
        revision: revision,
        expiry: expiry
      }

      with :ok <- fresh(pin, now), do: {:ok, pin, position}
    else
      {:error, :recorder_restarted} = error -> error
      _ -> {:error, :invalid_cursor}
    end
  end

  defp pin(_, _, _, _), do: {:error, :invalid_cursor}

  defp token_epoch(epoch, epoch), do: :ok

  defp token_epoch(epoch, _) do
    if Schema.id?(epoch, "ep_"),
      do: {:error, :recorder_restarted},
      else: {:error, :invalid_cursor}
  end

  defp first(%{missing: {_, last}}), do: last
  defp first(pin), do: pin.cut.bounds.after_seq

  defp token(type, position, pin, key) do
    cut = pin.cut
    losses = if cut.state == :sealed, do: nil, else: pack(cut.coverage.gaps)

    match = if is_map(cut.match), do: :claimed, else: cut.match

    data =
      :erlang.term_to_binary(
        {type, position, pin.expiry, cut.state, match, cut.bounds, pin.missing, pin.revision,
         losses, cut.coverage.trace},
        [:compressed]
      )

    signature = :crypto.mac(:hmac, :sha256, key, data)
    Base.url_encode64(cut.epoch <> signature <> data, padding: false)
  end

  defp pack(gaps) do
    until =
      Enum.find_value(gaps, 0, fn gap ->
        if Map.has_key?(gap, :interval_us), do: elem(gap.interval_us, 1)
      end)

    entries =
      for gap <- gaps, into: <<>> do
        index = Map.fetch!(@indices, {gap.family, gap.reason})
        <<index, gap.count::64>>
      end

    <<until::64, entries::binary>>
  end

  defp unpack(<<until::64, entries::binary>>, bounds) do
    for <<index, count::64 <- entries>> do
      {family, reason} = Enum.at(@keys, index)
      gap = Coverage.gap(family, reason, :node, :possible, count)

      if reason == :handler_down,
        do: Map.put(gap, :interval_us, {bounds.open_us, until}),
        else: gap
    end
  end

  defp fresh(pin, now) do
    cond do
      pin.cut.epoch != now.epoch -> {:error, :recorder_restarted}
      pin.expiry <= now.mono_us -> {:error, :cursor_expired}
      true -> :ok
    end
  end

  defp retained(pin, watermark) do
    case Revision.missing(pin.cut.bounds, watermark) do
      prefix when prefix == pin.missing -> :ok
      prefix -> {:error, {:snapshot_evicted, prefix}}
    end
  end

  defp scan(state, pin, position) do
    upper = pin.cut.bounds.through_seq

    if position == upper or not (pin.cut.match == :window or is_map(pin.cut.match)) do
      {:ok, %{rows: [], examined_through: position, evicted_through: first(pin)}}
    else
      state.store.scan.(%{
        epoch: pin.cut.epoch,
        after_seq: position,
        through_seq: upper,
        limit: 2000
      })
    end
  end

  defp select(pin, query, batch, position, key) do
    cut = pin.cut
    remaining = 65_536 - 8192 - metadata_bytes(cut)
    initial = {[], query.limit, remaining, position}
    {events, _, _, last} = Enum.reduce_while(batch.rows, initial, &examine(&1, &2, cut, query))
    more = last < cut.bounds.through_seq and (cut.match == :window or is_map(cut.match))

    %{
      cut: cut,
      missing: pin.missing,
      revision: pin.revision,
      events: Enum.reverse(events),
      examined: last - position,
      snapshot: token(:snapshot, first(pin), pin, key),
      next_cursor: if(more, do: token(:cursor, last, pin, key))
    }
  end

  defp metadata_bytes(cut) do
    gaps =
      Enum.map(cut.coverage.gaps, fn gap ->
        if Map.has_key?(gap, :interval_us),
          do: Map.update!(gap, :interval_us, &Tuple.to_list/1),
          else: gap
      end)

    cut
    |> Map.from_struct()
    |> put_in([:coverage, :gaps], gaps)
    |> Jason.encode_to_iodata!()
    |> IO.iodata_length()
  end

  defp examine(row, {acc, slots, bytes, _} = prior, cut, query) do
    seq = String.to_integer(row.payload["seq"])

    with {:ok, event} <- Cut.project(cut, row),
         true <- query.kind == nil or query.kind == event["kind"],
         true <- query.root_id == nil or query.root_id == event["root_id"] do
      size = IO.iodata_length(Jason.encode_to_iodata!(event)) + 1

      cond do
        size > bytes -> {:halt, prior}
        slots == 1 -> {:halt, {[event | acc], 0, bytes - size, seq}}
        true -> {:cont, {[event | acc], slots - 1, bytes - size, seq}}
      end
    else
      _ -> {:cont, {acc, slots, bytes, seq}}
    end
  end
end
