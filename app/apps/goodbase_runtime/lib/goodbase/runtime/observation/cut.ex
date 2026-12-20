defmodule GoodBase.Runtime.Observation.Cut do
  @moduledoc """
  Fixed selection metadata shared by CUT, STORE and sealed readers. Internal
  bounds are integer microseconds and sequences. Encode sequences as decimal
  strings at the wire boundary. A claim survives loss of its start record.

  CUT serializes opening (A,L), first close or scheduled TTL (B,H), then freeze
  (D,F) with STORE. The drain admits queued pre-close work, plus confirmed
  descendants of a claim until D. F equals H with zero grace. Publish sealed
  only after reconciliation. Capture node counter deltas once, never live totals.
  """

  alias GoodBase.Runtime.Observation.Event

  @type selector :: :window | %{view_id: binary(), view: binary(), event: binary()}
  @type claim :: %{root_id: binary(), root_event_id: binary(), start_us: non_neg_integer()}
  @type match_state :: :window | :armed | :target_lost | :no_match | claim()
  @type bounds :: %{
          after_seq: non_neg_integer(),
          open_us: non_neg_integer(),
          stop_seq: non_neg_integer() | nil,
          close_us: non_neg_integer() | nil,
          through_seq: non_neg_integer(),
          seal_us: non_neg_integer() | nil
        }
  @type family :: :http | :lv | :domain | :job | :db | :async | :render | :equality | :all
  @type loss ::
          :ingress_busy
          | :oversize
          | :projection
          | :context_lost
          | :mapping_lost
          | :handler_down
          | :pending_ingress
          | :root_start_missing
          | :open_span
          | :parent_missing
          | :reconciliation_incomplete
          | :enqueue_unknown
          | :source_disabled
          | :prehistory_unknown
  @type gap :: %{
          optional(:interval_us) => {non_neg_integer(), non_neg_integer()},
          family: family(),
          reason: loss(),
          scope: :node | :cut | :root,
          impact: :possible | :known | :unknown,
          count: non_neg_integer() | nil
        }
  @type coverage :: %{
          state: :pending | :partial | :unknown | :covered,
          policy: binary(),
          enabled: [family()],
          disabled: [family()],
          limitations: [atom()],
          gaps: [gap()],
          trace: :clear | :active | :unknown
        }
  @enforce_keys [
    :runtime_id,
    :epoch,
    :observation_id,
    :selector,
    :match,
    :state,
    :bounds,
    :coverage
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          runtime_id: binary(),
          epoch: binary(),
          observation_id: binary(),
          selector: selector(),
          match: match_state(),
          state: :open | :draining | :sealed,
          bounds: bounds(),
          coverage: coverage()
        }

  @doc "Applies frozen membership to a committed ordinary row before narrower page filters."
  @spec project(t(), Event.t()) ::
          {:ok, Event.payload()} | :excluded | {:error, :recorder_restarted}
  def project(%__MODULE__{epoch: epoch}, %Event{epoch: other}) when epoch != other,
    do: {:error, :recorder_restarted}

  def project(%__MODULE__{bounds: b, match: match}, row) do
    with {:ok, event} <- Event.public(row),
         seq = String.to_integer(event["seq"]),
         true <- seq > b.after_seq and seq <= b.through_seq,
         true <- event["mono_us"] >= b.open_us,
         true <- selected?(match, event, b) do
      late = b.close_us != nil and (seq > b.stop_seq or event["mono_us"] >= b.close_us)
      {:ok, Map.put(event, "late", late)}
    else
      _ -> :excluded
    end
  end

  defp selected?(:window, event, b), do: before?(event, b.close_us)
  defp selected?(%{root_id: root}, %{"root_id" => root} = event, b), do: before?(event, b.seal_us)
  defp selected?(_, _, _), do: false
  defp before?(_, nil), do: true
  defp before?(event, deadline), do: event["mono_us"] < deadline
end
