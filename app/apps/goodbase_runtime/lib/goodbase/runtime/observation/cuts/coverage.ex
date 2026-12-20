defmodule GoodBase.Runtime.Observation.Cuts.Coverage do
  @moduledoc "Epoch-local counter deltas and cut-specific evidence gaps."

  alias GoodBase.Runtime.Observation.{Cut, StoreContract}

  @families [:http, :lv, :domain, :job, :db, :async, :render, :equality]

  @doc "Starts coverage as pending and lists the source families disabled for this cut."
  @spec new([Cut.family()]) :: Cut.coverage()
  def new(enabled) do
    %{
      state: :pending,
      policy: "local-v1",
      enabled: enabled,
      disabled: @families -- enabled,
      limitations: [
        :matched_dispatch_only,
        :callback_only,
        :registered_domain_only,
        :wrapped_jobs_only,
        :finite_horizon,
        :in_flight_producers
      ],
      gaps: [],
      trace: :clear
    }
  end

  @doc "Records whether tracing overlapped the cut from opening to the supplied stop time."
  @spec trace(Cut.t(), map(), non_neg_integer()) :: Cut.t()
  def trace(cut, %{attachments: nil}, _), do: cut

  def trace(cut, state, stop) do
    result = state.attachments.contamination(cut.epoch, cut.bounds.open_us, stop)
    %{cut | coverage: %{cut.coverage | trace: result}}
  end

  @doc "Reports node-wide counter increases as possible loss and includes pending ingress at seal."
  @spec losses(map(), StoreContract.checkpoint(), integer(), boolean()) :: [Cut.gap()]
  def losses(initial, current, from, final?) do
    deltas =
      for {{family, reason} = key, total} <- current.losses,
          count = total - Map.get(initial, key, 0),
          count > 0 do
        loss = gap(family, reason, :node, :possible, count)

        if reason == :handler_down,
          do: Map.put(loss, :interval_us, {from, current.mono_us}),
          else: loss
      end

    if final? and current.pending > 0 do
      [gap(:all, :pending_ingress, :node, :possible, current.pending) | deltas]
    else
      deltas
    end
  end

  @doc "Builds a scoped coverage gap. Use `nil` when the affected count is unknown."
  @spec gap(Cut.family(), Cut.loss(), atom(), atom(), integer() | nil) :: Cut.gap()
  def gap(family, reason, scope, impact, count) do
    %{family: family, reason: reason, scope: scope, impact: impact, count: count}
  end

  @doc "Updates coverage, giving eviction and possible or known loss precedence over uncertainty."
  @spec update(Cut.t(), list(), term()) :: Cut.t()
  def update(cut, gaps, missing) do
    state =
      cond do
        missing != nil or Enum.any?(gaps, &(&1.impact != :unknown)) -> :partial
        gaps != [] or cut.match in [:target_lost, :no_match] -> :unknown
        cut.state != :sealed -> :pending
        true -> :covered
      end

    %{cut | coverage: %{cut.coverage | state: state, gaps: Enum.sort(gaps)}}
  end
end
