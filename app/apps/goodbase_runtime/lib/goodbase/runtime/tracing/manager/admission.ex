defmodule GoodBase.Runtime.Tracing.Manager.Admission do
  @moduledoc false
  alias GoodBase.Runtime.Observation.Schema
  alias GoodBase.Runtime.Tracing.Manager.{Selector, Writer}

  @doc "Binds the principal and command deadline to the recorder epoch, rejecting a stale runtime ID."
  @spec context(map(), map()) :: {:ok, map()} | {:error, atom()}
  def context(config, ctx) do
    if ctx.identity.runtime_id == config.runtime_id do
      {:ok,
       %{
         principal: config.principal.(ctx),
         runtime_id: config.runtime_id,
         epoch: config.clock.epoch,
         deadline_us:
           Writer.offset(
             config.clock,
             System.convert_time_unit(ctx.deadline_ms, :millisecond, :native)
           )
       }}
    else
      {:error, :stale_instance}
    end
  end

  @doc "Resolves a live target and trace definitions within the open observation’s scope and remaining lifetime."
  @spec prepare(map(), map(), map(), map()) :: {:ok, map()} | {:error, atom()}
  def prepare(config, ctx, cut, p) do
    id = p["observation_id"]

    with :ok <- epoch(cut, id),
         {:ok, session} <- config.get.(cut, id),
         :ok <- scope(session, p),
         {:ok, ref} <- process_id(config, ctx, cut, p),
         {:ok, pid} <- target(config, ctx, ref),
         {:ok, selection} <- Selector.resolve(config.index, p),
         :ok <- lifetime(config, session, p) do
      header = %{
        "schema" => "beam_trace.v1",
        "capture" => "call_arity",
        "backend" => "otp_session",
        "redaction" => "metadata_only",
        "runtime_id" => cut.runtime_id,
        "epoch" => cut.epoch,
        "observation_id" => id,
        "process_id" => ref,
        "view_id" => p["view_id"],
        "request_id" => p["request_id"],
        "max_events" => p["max_events"],
        "effective_max_events" => min(p["max_events"], Writer.capacity()),
        "duration_ms" => p["duration_ms"],
        "event_bytes" => 1024,
        "max_bytes" => 262_144,
        "excluded" => selection.excluded,
        "definitions" => Enum.map(selection.definitions, & &1.public)
      }

      if byte_size(Jason.encode!(header)) <= 14 * 1024 do
        {:ok,
         %{header: header, target: pid, defs: selection.definitions, expires: session.expires_us}}
      else
        {:error, :scope_too_broad}
      end
    end
  end

  defp epoch(%{epoch: "ep_" <> hex}, <<"obs_", hex::binary-size(32), "_", _::binary>>), do: :ok
  defp epoch(_, _), do: {:error, :stale_epoch}

  defp scope(%{cut: %{state: :open, selector: :window}}, _), do: :ok
  defp scope(%{cut: %{state: :open, selector: %{view_id: v}}}, %{"view_id" => v}), do: :ok
  defp scope(%{cut: %{state: :open}}, _), do: {:error, :scope_mismatch}
  defp scope(_, _), do: {:error, :observation_closed}

  defp lifetime(config, session, p) do
    if Writer.now(config.clock) + p["duration_ms"] * 1000 <= session.expires_us,
      do: :ok,
      else: {:error, :observation_closed}
  end

  defp process_id(_, _, _, %{"process_id" => ref}), do: {:ok, ref}

  defp process_id(config, ctx, cut, %{"view_id" => id}) do
    case config.view.(cut, id, ctx.identify) do
      {:ok, ref} -> {:ok, ref}
      _ -> {:error, :target_gone}
    end
  end

  defp target(config, ctx, ref) do
    with true <- Schema.id?(ref, "pr_"),
         {:ok, pid} when is_pid(pid) and node(pid) == node() <- ctx.resolve.(ref),
         true <- pid not in [self(), config.owner, config.recorder] and Process.alive?(pid),
         true <- config.eligible?.(pid) do
      {:ok, pid}
    else
      _ -> {:error, :target_gone}
    end
  end

  @doc "Scopes a start request ID to its principal and observation for retries."
  @spec key(map(), map()) :: tuple()
  def key(cut, p), do: {cut.principal, p["observation_id"], p["request_id"]}

  @doc "Hashes normalized parameters deterministically to detect conflicting reuse of a request ID."
  @spec digest(map()) :: binary()
  def digest(p), do: :crypto.hash(:sha256, :erlang.term_to_binary(p, [:deterministic]))

  @doc "Reserves the trace header with the observation sink, naming the calling process as lease owner."
  @spec reserve(map(), map(), map(), binary()) :: {:ok, map()} | {:error, atom()}
  def reserve(config, cut, plan, digest) do
    h = plan.header

    request = %{
      observation_id: h["observation_id"],
      process_id: h["process_id"],
      view_id: h["view_id"],
      owner: self(),
      duration_ms: h["duration_ms"],
      request_digest: digest,
      header: Jason.encode!(h),
      definitions: Map.new(h["definitions"], &{&1["id"], &1["mfa"]})
    }

    config.sink.reserve(cut, request)
  catch
    _, _ -> {:error, :observation_sink_unavailable}
  end

  @doc "Checks the lease against the planned observation and clock origin and requires 1 to 64 credits."
  @spec valid_lease?(map(), map(), map()) :: boolean()
  def valid_lease?(clock, lease, h) do
    lease.runtime_id == h["runtime_id"] and lease.epoch == h["epoch"] and
      lease.observation_id == h["observation_id"] and Schema.id?(lease.trace_id, "tr_") and
      lease.origin_native == clock.origin_native and is_reference(lease.token) and
      lease.credits in 1..64
  end
end
