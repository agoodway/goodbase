defmodule GoodBase.Runtime.Observation.CutContract do
  @moduledoc """
  CUT lifecycle after access checks and tab resolution. Context is internal.
  Times use the recorder epoch. Claim atomically consumes an arm before stage.
  Repeated close preserves the winner and the original B,H. While reconciling
  report draining. Expired sessions never resolve to replacement sessions.

  A first page fixes selector, bounds, coverage and filters. Authenticate the
  snapshot and cursor against principal, runtime, epoch, query and limit for
  at most 60 seconds and never beyond session expiry. Resume after the last
  examined sequence, even on an empty page. Replay a snapshot from the start.
  Both traversal tokens are capped at 2 KiB. Publication must also fit the
  complete wire envelope. Include missing prefixes on first read and roll
  coverage up to partial on eviction. A claim returns the observation ID.
  sealed_cut takes the expected revision ID, or nil for a fresh read.
  """
  alias GoodBase.Runtime.Observation.{Cut, Event, Revision}

  @type context :: %{
          optional(:equality) => boolean(),
          principal: binary(),
          runtime_id: binary(),
          epoch: binary(),
          deadline_us: non_neg_integer()
        }
  @type open :: %{
          selector: Cut.selector(),
          ttl_ms: 1000..300_000,
          grace_ms: 0..5000,
          retry_digest: nil | <<_::256>>
        }
  @type session :: %{
          cut: Cut.t(),
          expires_us: non_neg_integer(),
          grace_ms: 0..5000,
          revision: binary() | nil,
          missing: Revision.prefix()
        }
  @type claim :: %{
          epoch: binary(),
          view_id: binary(),
          view: binary(),
          event: binary(),
          claim: Cut.claim()
        }
  @type query :: %{
          kind: binary() | nil,
          root_id: binary() | nil,
          limit: 1..200,
          traversal: :first | {:snapshot, binary()} | {:cursor, binary()}
        }
  @type page :: %{
          cut: Cut.t(),
          revision: binary() | nil,
          missing: Revision.prefix(),
          events: [Event.payload()],
          snapshot: binary(),
          next_cursor: binary() | nil,
          examined: 0..2000
        }
  @type error ::
          {:error,
           :capacity
           | :key_conflict
           | :target_busy
           | :target_lost
           | :observation_open
           | :observation_expired_or_unknown
           | :recorder_restarted
           | :snapshot_changed
           | :cursor_expired
           | :invalid_cursor
           | {:snapshot_evicted, {pos_integer(), pos_integer()}}}
  @callback open(context(), open()) :: {:ok, session()} | error()
  @callback claim(claim()) :: :unmatched | {:ok, binary()} | {:error, :recorder_restarted}
  @callback get(context(), binary()) :: {:ok, session()} | error()
  @callback stop(context(), binary()) :: {:ok, session()} | error()
  @callback sealed_cut(context(), binary(), binary() | nil) :: {:ok, Revision.t()} | error()
  @callback events(context(), binary(), query()) :: {:ok, page()} | error()
end
