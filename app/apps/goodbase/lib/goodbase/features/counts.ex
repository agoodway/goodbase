defmodule GoodBase.Features.Counts do
  @moduledoc """
  Supplies production counts per operation for the units report, so core
  never references the app that records them. Register the provider:

      config :goodbase, GoodBase.Features, counts: MyApp.FeatureCounts

  Every requested operation has an entry with its buckets and its p95
  duration. An operation with nothing recorded has no buckets.

  Buckets: one per recorded interval and build, oldest first. `coverage` says
  how much of the interval was recorded: `:complete`, `:partial` (some
  minutes are missing, so the counts are a lower bound and the report shows
  "at least N") or `:unknown` (the recorder cannot tell). A recorded
  interval with no calls has empty `outcomes`. An interval that was not
  recorded has no bucket, so "no calls" and "not recorded" stay different.

  `p95_us`: the 95th percentile duration in microseconds over the whole
  window, from the merged duration histogram of every bucket, or nil when
  no call was timed. It is the upper bound of the histogram bucket that
  holds the 95th percentile, so the true value is at most this, or
  `:overflow` when that is the histogram's last, unbounded bucket.
  Percentiles of separate buckets cannot be combined, so the provider
  computes it.

  `minutes`: every minute of the window goes in exactly one count, checked
  in this order. `recorded`: some collector wrote a heartbeat for this
  operation and revision. `not_recorded`: none did, but some collector wrote
  one for another operation. `no_collector`: no collector wrote a heartbeat.
  A minute is judged across all builds, so during a rolling deploy a minute
  where an old build doesn't observe the operation and a new one does is
  `recorded`. `recorded` includes partly recorded minutes, so read
  completeness from the buckets' `coverage`, never from `recorded` alone.
  If nothing at all is observed, nothing writes heartbeats and every minute
  is `no_collector`. The counts cover only minutes the recorder keeps and
  has had time to write, so they can sum to less than the window: the
  provider says which.

  `answers` (optional): `%{recorded: boolean, complete: boolean | :unknown,
  comparable: boolean}` for the whole window. `complete` is `:unknown` when
  the provider has no list of expected sources. The units page says when
  failures began only when `complete` is `true`, and otherwise names the
  first recorded failure.

  Return `{:error, :not_configured}` when the recorder was never set up, so
  the report shows how to, and `{:error, :unavailable}` when it cannot answer.
  """

  @type outcome ::
          :success
          | :accepted
          | :invalid
          | :rejected
          | :cancelled
          | :failed
          | :unknown
          | :exception
  @type key :: {String.t(), pos_integer()}
  @type window :: %{from: DateTime.t(), to: DateTime.t(), bucket_seconds: pos_integer()}
  @type coverage :: :complete | :partial | :unknown
  @type bucket :: %{
          at: DateTime.t(),
          build_id: String.t(),
          coverage: coverage(),
          outcomes: %{optional(outcome()) => non_neg_integer()}
        }
  @type minutes :: %{
          recorded: non_neg_integer(),
          not_recorded: non_neg_integer(),
          no_collector: non_neg_integer()
        }
  @type answers :: %{recorded: boolean(), complete: boolean() | :unknown, comparable: boolean()}
  @type operation :: %{
          required(:buckets) => [bucket()],
          required(:p95_us) => non_neg_integer() | :overflow | nil,
          required(:minutes) => minutes(),
          optional(:answers) => answers()
        }
  @type result :: %{optional(key()) => operation()}

  @doc "Buckets, minutes and the window's p95 in `[from, to)` for each requested operation."
  @callback counts([key()], window()) ::
              {:ok, result()} | {:error, :not_configured | :unavailable}
end
