defmodule GoodBase.Runtime.Observation.Cuts.Session do
  @moduledoc "Session transitions and immutable writer checkpoints for one observation."

  alias GoodBase.Runtime.Observation.{Cut, CutContract, Revision, Schema}
  alias GoodBase.Runtime.Observation.Cuts.{Arms, Coverage}

  @doc "Validates session limits and copies the resolved selector and retry digest for retention."
  @spec normalize(term()) :: {:ok, CutContract.open()} | {:error, :unsupported_selector}
  def normalize(%{ttl_ms: ttl, grace_ms: grace, retry_digest: digest, selector: selector} = opts)
      when map_size(opts) == 4 and ttl in 1000..300_000 and grace in 0..5000 and
             (is_nil(digest) or byte_size(digest) == 32) do
    with {:ok, clean} <- selector(selector) do
      {:ok, %{opts | selector: clean, retry_digest: digest && :binary.copy(digest)}}
    end
  end

  def normalize(_), do: {:error, :unsupported_selector}

  defp selector(:window), do: {:ok, :window}

  defp selector(%{view_id: id, view: view, event: event} = selector)
       when map_size(selector) == 3 and byte_size(view) in 1..96 and byte_size(event) in 1..96 do
    if Schema.id?(id, "lv_") and String.valid?(view) and String.valid?(event) and
         view != "other" and event != "other" do
      {:ok, %{view_id: :binary.copy(id), view: :binary.copy(view), event: :binary.copy(event)}}
    else
      {:error, :unsupported_selector}
    end
  end

  defp selector(_), do: {:error, :unsupported_selector}

  @doc "Reserves writer deadlines before arming the selector and returns the session and opening checkpoint."
  @spec open(map(), binary(), CutContract.open()) :: {:ok, map(), map()} | {:error, atom()}
  def open(state, principal, opts) do
    with :ok <- available(state, opts.selector),
         {:ok, now, ref} <-
           state.store.schedule.(state.epoch, opts.ttl_ms * 1000, opts.grace_ms * 1000) do
      {:ok, build(state, principal, opts, now, ref), now}
    end
  end

  defp available(_, :window), do: :ok

  defp available(state, selector) do
    cond do
      :ets.member(state.arms, selector.view_id) -> {:error, :target_busy}
      not state.live?.(selector.view_id) -> {:error, :target_lost}
      true -> :ok
    end
  end

  defp build(state, principal, opts, now, ref) do
    "ep_" <> hex = now.epoch
    expires = now.mono_us + opts.ttl_ms * 1000

    cut = %Cut{
      runtime_id: state.runtime_id,
      epoch: now.epoch,
      observation_id: id("obs_" <> hex <> "_"),
      selector: opts.selector,
      state: :open,
      match: if(opts.selector == :window, do: :window, else: :armed),
      bounds: %{
        open_us: now.mono_us,
        after_seq: now.latest_seq,
        close_us: nil,
        stop_seq: nil,
        through_seq: now.latest_seq,
        seal_us: nil
      },
      coverage: Coverage.new(state.enabled)
    }

    true = Arms.publish(state.arms, cut, expires)

    %{
      cut: cut,
      reservation: ref,
      principal: principal,
      opts: opts,
      expires_us: expires,
      initial: now.losses,
      frozen: false,
      revision: nil,
      missing: nil,
      grace_ms: opts.grace_ms
    }
  end

  @doc "Cancels the writer reservation, keeping its reference in the session if cancellation fails."
  @spec release(map(), map()) :: map()
  def release(%{reservation: nil} = s, _), do: s

  def release(s, state) do
    case state.store.cancel.(s.reservation) do
      :ok -> %{s | reservation: nil}
      {:error, _} -> s
    end
  end

  defp id(prefix), do: prefix <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  @doc "Checks whether the five-minute retention period after the seal deadline has elapsed."
  @spec expired?(map(), integer()) :: boolean()
  def expired?(s, now) do
    seal = s.cut.bounds.seal_us || s.expires_us + s.grace_ms * 1000
    now >= seal + 300_000_000
  end

  @doc "Resolves pending stops and applies due transitions using the original writer deadlines."
  @spec advance(map(), map(), map()) :: {:ok, map()} | {:error, atom()}
  def advance(%{closing: true} = s, state, now) do
    with {:ok, high} <- state.store.close.(s.reservation) do
      draining = finish_stop(Map.delete(s, :closing), state, high)
      advance(draining, state, now)
    end
  end

  def advance(%{cut: %{state: :open}} = s, state, now) when now.mono_us >= s.expires_us do
    with %{epoch: _} = high <- checkpoint_at(state, s.expires_us) do
      draining = close(s, state, Arms.close(state.arms, s.cut), high)

      if s.grace_ms == 0,
        do: {:ok, freeze(draining, state, high)},
        else: advance(draining, state, now)
    end
  end

  def advance(%{frozen: false, cut: %{state: :draining, bounds: b}} = s, state, now)
      when now.mono_us >= b.seal_us do
    with %{epoch: _} = final <- checkpoint_at(state, b.seal_us) do
      {:ok, freeze(s, state, final)}
    end
  end

  def advance(%{frozen: true} = s, state, now) do
    s = release(s, state)
    {:ok, if(s.cut.state == :sealed, do: bind(s, now.evicted_through), else: s)}
  end

  def advance(%{cut: %{state: :open, selector: %{view_id: id}}} = s, state, _) do
    unless state.live?.(id), do: Arms.lost(state.arms, state.epoch, id)
    {:ok, s}
  end

  def advance(s, _, _), do: {:ok, s}

  @doc "Blocks new claims and requests closure. Retain the returned session even on error for retries."
  @spec stop(map(), map(), map()) :: {:ok, map(), map()} | {:error, atom(), map()}
  def stop(%{cut: %{state: :open}} = s, state, _) do
    case prepare_fence(state, s.cut.observation_id) do
      {:ok, fence} -> stop_writer(s, state, fence)
      _ -> {:error, :busy, s}
    end
  end

  def stop(s, _, now), do: {:ok, s, now}

  defp prepare_fence(%{attachments: nil}, _), do: {:ok, :reversible}

  defp prepare_fence(state, id) do
    with :ok <- state.attachments.prepare_close(state.epoch, id), do: {:ok, :irreversible}
  end

  defp stop_writer(s, state, fence) do
    result = Arms.close(state.arms, s.cut)

    case state.store.close.(s.reservation) do
      {:ok, high} ->
        {:ok, finish_stop(s, state, high), high}

      {:error, :busy} when fence == :reversible ->
        if result == :no_match, do: Arms.restore(state.arms, s.cut)
        {:error, :busy, s}

      {:error, reason} when reason in [:busy, :timeout] ->
        {:error, reason, Map.put(s, :closing, true)}

      {:error, reason} ->
        {:error, reason, s}
    end
  end

  defp finish_stop(s, state, high) do
    draining = close(s, state, Arms.read(state.arms, s.cut), high)
    if s.grace_ms == 0, do: freeze(draining, state, high), else: draining
  end

  defp close(s, state, result, high) do
    bounds = %{
      s.cut.bounds
      | stop_seq: high.latest_seq,
        close_us: high.mono_us,
        seal_us: high.mono_us + s.grace_ms * 1000,
        through_seq: high.latest_seq
    }

    if state.attachments do
      state.attachments.closing(
        state.epoch,
        s.cut.observation_id,
        bounds.close_us,
        bounds.seal_us
      )
    end

    %{s | cut: %{s.cut | state: :draining, match: result, bounds: bounds}}
  end

  defp freeze(s, state, final) do
    Arms.release(state.arms, s.cut)
    gaps = Coverage.losses(s.initial, final, s.cut.bounds.open_us, true)
    cut = put_in(s.cut, [Access.key(:bounds), :through_seq], final.latest_seq)
    cut = Coverage.trace(cut, state, cut.bounds.seal_us)
    release(%{s | frozen: true, initial: nil, cut: Coverage.update(cut, gaps, nil)}, state)
  end

  @doc "Merges reconciliation gaps into the frozen cut and binds its revision to retained history."
  @spec seal(map(), list(), integer()) :: map()
  def seal(s, gaps, evicted) do
    cut = %{s.cut | state: :sealed}
    updated = Coverage.update(cut, gaps ++ cut.coverage.gaps, nil)
    bind(%{s | cut: updated}, evicted)
  end

  defp bind(s, evicted) do
    prefix = Revision.missing(s.cut.bounds, evicted)

    if s.revision == nil or s.missing != prefix do
      cut = Coverage.update(s.cut, s.cut.coverage.gaps, prefix)
      {:ok, revision} = Revision.bind(cut, evicted, id("rev_"))
      %{s | cut: cut, revision: revision.id, missing: prefix}
    else
      s
    end
  end

  @doc "Returns the session’s visible bounds, match and coverage, including any evicted prefix."
  @spec snapshot(map(), map(), map()) :: CutContract.session()
  def snapshot(s, state, now) do
    cut =
      if s.frozen do
        s.cut
      else
        match = if s.cut.state == :open, do: Arms.read(state.arms, s.cut), else: s.cut.match
        gaps = Coverage.losses(s.initial, now, s.cut.bounds.open_us, false)
        bounds = %{s.cut.bounds | through_seq: max(now.latest_seq, s.cut.bounds.through_seq)}

        %{s.cut | bounds: bounds, match: match}
        |> Coverage.update(gaps, nil)
        |> Coverage.trace(state, now.mono_us + 1)
      end

    missing = Revision.missing(cut.bounds, now.evicted_through)

    %{
      cut: Coverage.update(cut, cut.coverage.gaps, missing),
      revision: s.revision,
      missing: missing,
      expires_us: s.expires_us,
      grace_ms: s.grace_ms
    }
  end

  @doc "Reads the current writer checkpoint and rejects a change of recorder epoch."
  @spec checkpoint(map()) :: map() | {:error, atom()}
  def checkpoint(state), do: verify(state.store.checkpoint.(), state.epoch)

  @doc "Looks up a checkpoint at the given time in microseconds and verifies its epoch."
  @spec checkpoint_at(map(), integer()) :: map() | {:error, atom()}
  def checkpoint_at(state, at), do: verify(state.store.checkpoint_at.(at), state.epoch)

  defp verify(%{epoch: epoch} = point, epoch), do: point
  defp verify({:error, reason}, _), do: {:error, reason}
  defp verify(_, _), do: {:error, :recorder_restarted}
end
