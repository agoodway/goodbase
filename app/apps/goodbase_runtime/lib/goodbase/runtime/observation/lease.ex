defmodule GoodBase.Runtime.Observation.Lease do
  @moduledoc """
  SINK contract for P4's bounded writer. Reserve header and terminal space on
  an authorized open observation before installation. Check target against
  the monitored view and remaining lifetime. Keep the binding private. Track
  contamination from first possible activation until confirmed disarm even
  if no entry commits. Unknown cleanup means unknown timing coverage.

  P4 supplies vetted JSON header and terminal summary binaries within a
  combined 16 KiB reservation, including definitions. Activate before the
  first mutation with its monotonic time. Append at most 16 points per batch
  with a 100 ms deadline. SINK assigns IDs, stages via Event.trace/3, and
  returns acknowledgments in input order. An error can leave a committed
  prefix. Reconcile by trace sequence before finalizing.

  A batch spends one credit per entry until ack (64 outstanding globally).
  Acknowledge committed entries only, deduplicated by trace_id and trace_seq.
  The monitored owner receives {:observation_closing, token, close_us, seal_us}.
  Close fences starts. At seal, expiry or owner death interrupt unfinished
  headers with unknown tail, reject further writes and notify cleanup. Never
  extend observation grace. A read requires the original authorized header.
  """
  alias GoodBase.Runtime.Observation.{CutContract, Event}

  @type request :: %{
          observation_id: binary(),
          process_id: binary(),
          view_id: binary() | nil,
          owner: pid(),
          duration_ms: 100..15_000,
          definitions: %{binary() => binary()},
          request_digest: <<_::256>>,
          header: binary()
        }
  @type t :: %{
          runtime_id: binary(),
          epoch: binary(),
          observation_id: binary(),
          trace_id: binary(),
          token: reference(),
          expires_us: non_neg_integer(),
          anchor_utc: DateTime.t(),
          origin_native: integer(),
          credits: 1..64
        }
  @type point :: %{trace_seq: 1..500, definition_id: binary(), mono_us: non_neg_integer()}
  @type ack :: %{trace_seq: 1..500, seq: binary(), event_id: binary(), span_id: binary()}
  @type terminal :: %{
          state: :failed | :stopped | :interrupted,
          cutoff_us: non_neg_integer() | nil,
          disarmed_us: non_neg_integer() | nil,
          unknown_tail: boolean(),
          summary: binary()
        }
  @type error ::
          {:error,
           :observation_sink_unavailable
           | :recorder_restarted
           | :busy
           | :target_mismatch
           | :observation_closed
           | :lease_expired
           | :sink_backpressure
           | :fenced
           | :not_found}
  @callback reserve(CutContract.context(), request()) :: {:ok, t()} | error()
  @callback activate(t(), active_from_us :: non_neg_integer()) :: :ok | error()
  @callback append(t(), [point()], deadline_us :: non_neg_integer()) :: {:ok, [ack()]} | error()
  @callback finish(t(), terminal()) ::
              {:ok, terminal()} | {:error, {:closing, non_neg_integer()}} | error()
  @callback read(CutContract.context(), observation_id :: binary(), trace_id :: binary(), %{
              cursor: binary() | nil,
              limit: 1..100
            }) ::
              {:ok,
               %{
                 header: binary(),
                 terminal: terminal() | nil,
                 events: [Event.payload()],
                 next_cursor: binary() | nil
               }}
              | error()
              | {:error, {:history_evicted, pos_integer()}}
end
