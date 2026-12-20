defmodule GoodBase.Runtime.Observation.StoreContract do
  @moduledoc """
  STORE boundary. EMIT calls stage on a generation-specific ingress handle.
  The writer alone calls commit, after checking session deadlines. A rejected
  stage consumes no sequence. Tickets order visible slots, never evidence.
  Cache ingress at attachment. EMIT calls record_loss for failures before
  staging. STORE counts ingress_busy itself. SINK uses the same slots after
  credit admission. The writer checks its trace fence again before commit.
  Trace pressure is accounted separately from ordinary source losses.

  checkpoint is taken under writer serialization. scan reads (after, through]
  in ascending numeric commit order under that same serialization. Include
  private rows in examined counts. Only trusted in-VM readers see rows.
  Recheck eviction before releasing a result.
  """
  alias GoodBase.Runtime.Observation.{Cut, Event}

  @type ingress :: %{
          epoch: binary(),
          slots: :ets.tid(),
          ticket: :atomics.atomics_ref(),
          counters: :counters.counters_ref()
        }
  @type checkpoint :: %{
          epoch: binary(),
          mono_us: non_neg_integer(),
          latest_seq: non_neg_integer(),
          evicted_through: non_neg_integer(),
          oldest_us: non_neg_integer() | nil,
          pending: 0..512,
          losses: %{{Cut.family(), Cut.loss()} => non_neg_integer()}
        }
  @type scan :: %{
          epoch: binary(),
          after_seq: non_neg_integer(),
          through_seq: non_neg_integer(),
          limit: 1..2000
        }
  @type batch :: %{
          rows: [Event.t()],
          examined_through: non_neg_integer(),
          evicted_through: non_neg_integer()
        }
  @callback ingress() :: {:ok, ingress()} | {:error, :disabled}
  @callback record_loss(ingress(), Cut.family(), Cut.loss()) ::
              :ok | {:error, :recorder_restarted}
  @callback stage(ingress(), Event.t()) :: :ok | {:error, :ingress_busy | :recorder_restarted}
  @callback commit(Event.t(), committed_at_us :: non_neg_integer()) ::
              {:ok, Event.t()} | {:error, :recorder_restarted | :fenced}
  @callback checkpoint() :: checkpoint()
  @callback scan(scan()) :: {:ok, batch()} | {:error, :recorder_restarted}
end
