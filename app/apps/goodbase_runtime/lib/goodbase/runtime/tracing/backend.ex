defmodule GoodBase.Runtime.Tracing.Backend do
  @moduledoc """
  Internal asynchronous adapter for one already authorized and reserved lease.

  The calling coordinator owns the run. Monitor the returned guard and keep the
  private escrow until confirmed destruction. On guard loss or a missed cleanup
  deadline call destroy/1 from escrow and fence admission until confirmed.
  Messages to the coordinator are tagged with this module and the run:

    * `{Backend, run, {:escrow, session, collector}}` requires arm/1 after
      recording the handle, setting monitors and rechecking the lease.
    * `{Backend, run, {:armed, native_time}}` opens the capture window.
    * `{Backend, run, {:stopped, result}}` ends delivery. Reconcile with the
      recorder before sealing, including any interrupted or unacknowledged writes.

  A dedicated writer receives `{Backend, run, {:batch, ref, entries}}`.
  Resolve each exact MFA against the frozen definitions, apply the lease byte
  budget and recorder fence, and ack/3 only after commit. Reject stale runs.
  All times are VM native monotonic units. No handle or message is a wire DTO.
  """

  alias GoodBase.Runtime.Tracing.Backend.Guard
  alias GoodBase.Runtime.Tracing.Backend.Session

  @type run :: {pid(), reference()}
  @type plan :: %{
          target: pid(),
          writer: pid(),
          definitions: %{required(mfa()) => binary()},
          deadline: integer(),
          max_events: 1..500
        }
  @type entry :: %{trace_seq: pos_integer(), mfa: mfa(), native_time: integer()}

  @doc "Checks the running OTP line and all required primitives without creating a session."
  @spec supported?() :: boolean()
  def supported?, do: Session.supported?(System.otp_release(), :trace)

  @doc "Starts a monitored guard. The absolute deadline includes setup and escrow."
  @spec start(plan()) :: {:ok, run(), reference()} | {:error, atom()}
  def start(plan) do
    with true <- supported?(),
         :ok <- validate(plan) do
      owner = self()
      token = make_ref()
      {pid, monitor} = spawn_monitor(fn -> Guard.run(owner, token, plan) end)
      {:ok, {pid, token}, monitor}
    else
      false -> {:error, :unsupported_otp}
      error -> error
    end
  end

  @doc "Acknowledges escrow and permits installation."
  @spec arm(run()) :: :ok
  def arm(run), do: notify(run, :arm)

  @doc "Requests a clean drain or an immediate abort. Safe to repeat."
  @spec stop(run(), atom()) :: :ok
  def stop(run, reason \\ :requested)
      when reason in [
             :requested,
             :observation_closed,
             :deadline,
             :recorder_reset,
             :sink_backpressure,
             :event_limit,
             :byte_limit,
             :rate_limit,
             :code_changed,
             :owner_down
           ] do
    notify(run, {:stop, reason})
  end

  @doc "Returns one batch credit or signals a writer failure."
  @spec ack(run(), reference(), atom()) :: :ok
  def ack(run, ref, status)
      when is_reference(ref) and
             status in [:ok, :sink_backpressure, :byte_limit, :recorder_reset, :writer_down] do
    notify(run, {:ack, ref, status})
  end

  @doc "Fallback teardown by the coordinator using only the private escrow."
  @spec destroy(Session.handle()) :: :confirmed | :cleanup_unconfirmed
  defdelegate destroy(session), to: Session

  defp notify({pid, token}, message) do
    send(pid, {token, message})
    :ok
  end

  defp validate(
         %{target: target, writer: writer, definitions: defs, max_events: max, deadline: deadline} =
           plan
       )
       when map_size(plan) == 5 and map_size(defs) in 1..16 and max in 1..500 and
              is_integer(deadline) do
    with :ok <- workers(target, writer), :ok <- budget(deadline) do
      validate_code(defs)
    end
  end

  defp validate(_), do: {:error, :invalid_selector}

  defp workers(target, writer)
       when is_pid(target) and is_pid(writer) and target != writer and target != self() and
              node(target) == node() and node(writer) == node() do
    if Process.alive?(target), do: writer_status(writer), else: {:error, :target_gone}
  end

  defp workers(_, _), do: {:error, :invalid_selector}

  defp writer_status(writer) do
    if Process.alive?(writer), do: :ok, else: {:error, :writer_down}
  end

  defp budget(deadline) do
    remaining = deadline - System.monotonic_time()

    cond do
      remaining <= 0 -> {:error, :deadline}
      remaining > System.convert_time_unit(15, :second, :native) -> {:error, :invalid_duration}
      true -> :ok
    end
  end

  defp validate_code(defs) do
    cond do
      not exact?(defs) -> {:error, :invalid_selector}
      not Session.current?(defs) -> {:error, :code_changed}
      true -> :ok
    end
  end

  defp exact?(defs) do
    Enum.all?(defs, &export?/1) and
      defs |> Map.keys() |> Enum.uniq_by(&elem(&1, 0)) |> length() <= 4
  end

  defp export?({{m, f, a}, <<_::128>>})
       when is_atom(m) and m != :_ and is_atom(f) and f != :_ and a in 0..255,
       do: function_exported?(m, f, a)

  defp export?(_), do: false
end
