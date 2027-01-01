defmodule GoodBase.Runtime.Production.EventBuffer.Capture do
  @moduledoc """
  Single monitored incident subscriber. The writer retains the terminal under
  a bounded ticket even if its ring row is evicted during reservation. Only
  the subscribing process can redeem tickets. No callback runs in the writer.
  The terminal carries :detail only when the ring retained a supplement.
  Captured units' drops stay readable here instead of draining with the audit counts.
  """
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.EventBuffer.Ring
  alias GoodBase.Runtime.Production.{Fields, OperationDrops, Policy}
  alias GoodBase.Runtime.Production.Incidents.{Admission, Rules}

  @doc "Send a private subscription, ticket, cut or accounting request to the writer."
  @spec request(pid(), term()) :: term()
  def request(pid, message) do
    GenServer.call(pid, {:capture, message}, 1000)
  catch
    :exit, _ -> {:error, :store_unavailable}
  end

  @doc "Run on the writer, matching the subscription to the exact boot and lease process."
  @spec handle(term(), pid(), map()) :: {term(), map() | nil}
  def handle(
        {:subscribe, pin, boot, release, lease},
        owner,
        %{capture: nil, pin: pin, runtime_id: boot, lease: lease} = state
      ) do
    if node(owner) == node() and Fields.label?(release) and Lease.valid?(lease, pin) do
      admission =
        Admission.new(%{
          policy: state.policy,
          runtime_id: boot,
          limits: Policy.limits(state.policy)
        })

      {:ok,
       %{
         owner: owner,
         monitor: Process.monitor(owner),
         policy: state.policy,
         admission: admission,
         operation_drops: %{},
         release: release,
         pending: %{}
       }}
    else
      {{:error, :forbidden}, nil}
    end
  end

  def handle(message, owner, %{capture: %{owner: owner} = sub} = state),
    do: dispatch(message, sub, state)

  def handle(_, _, state), do: {{:error, :forbidden}, state.capture}

  defp dispatch({:terminal, ticket}, sub, _) do
    {Map.fetch(sub.pending, ticket), sub}
  end

  defp dispatch({:release, ticket}, sub, _), do: {:ok, release(sub, ticket)}

  defp dispatch({:drops, scope}, sub, _) do
    {drops, admission} = Admission.drain(sub.admission)
    history = sub.operation_drops

    {selected, retained} =
      case scope do
        :maintain ->
          retained =
            OperationDrops.prune(
              history,
              Policy.limits(sub.policy).retention_seconds,
              DateTime.utc_now()
            )

          {retained, retained}

        account ->
          {Map.take(history, [account]), history}
      end

    {{:ok, drops, selected}, %{sub | admission: admission, operation_drops: retained}}
  end

  defp dispatch(
         {:cut, ticket, %{actor: :system, policy: pin, binding: binding}},
         sub,
         %{pin: pin} = state
       ) do
    with {:ok, t} <- Map.fetch(sub.pending, ticket),
         true <- binding == trigger(state.policy, t),
         %{} = ring <- state.rings[state.accounts[t.account_id]],
         true <- Lease.valid?(state.lease, pin, t.account_id) do
      now = state.clock.()
      {{:ok, snapshot(ring, t, now)}, sub}
    else
      _ -> {{:error, :forbidden}, sub}
    end
  end

  defp dispatch(_, sub, _), do: {{:error, :forbidden}, sub}

  @doc "Derive the exact system binding from the first matching committed rule."
  @spec trigger(Policy.t(), map()) :: GoodBase.Runtime.Production.TenantGrant.trigger()
  def trigger(policy, terminal) do
    {:ok, rule} = Rules.match_rule(policy, terminal)

    terminal
    |> Map.take([:deployment, :account_id, :runtime_id, :observation_id])
    |> Map.merge(%{trigger_event_id: terminal.event_id, rule_id: rule.id, link: rule.link})
  end

  @doc "Forget the queued work of a generation that lost its lease."
  @spec cancel(map() | nil) :: map() | nil
  def cancel(nil), do: nil

  def cancel(sub) do
    Enum.reduce(sub.pending, sub, fn {ticket, event}, acc ->
      acc |> lost(event) |> release(ticket)
    end)
  end

  defp lost(sub, event) do
    %{sub | operation_drops: OperationDrops.record(sub.operation_drops, sub.policy, event)}
  end

  defp release(sub, ticket) do
    %{
      sub
      | pending: Map.delete(sub.pending, ticket),
        admission: Admission.release(sub.admission, ticket)
    }
  end

  @doc "Offer only a newly committed root terminal, after all ring budget checks."
  @spec commit(map() | nil, map(), map(), map(), integer()) :: map() | nil
  def commit(%{} = sub, old, ring, %{"phase" => phase, "root_id" => root} = row, stamp)
      when phase in ["stop", "exception"] do
    h = ring.handle

    with %{terminal: nil} <- old.roots[root],
         %{terminal: %{} = terminal} = cut <- ring.roots[root],
         {:ok, at, 0} <- DateTime.from_iso8601(terminal.at) do
      event = %{
        deployment: h.deployment,
        account_id: h.account_id,
        runtime_id: h.runtime_id,
        release_id: sub.release,
        epoch: h.epoch,
        root_id: root,
        observation_id: cut.id,
        event_id: terminal.event_id,
        seq: cut.rank,
        mono_us: terminal.mono_us,
        triggered_at: at,
        kind: :handle_event,
        phase: if(phase == "stop", do: :stop, else: :exception),
        action: if(cut.action != "other", do: cut.action),
        duration_us: row["duration_us"]
      }

      event = if cut.detail, do: Map.put(event, :detail, cut.detail), else: event
      offer(sub, {h.node.fence, stamp}, event)
    else
      _ -> sub
    end
  end

  def commit(sub, _, _, _, _), do: sub

  defp offer(sub, fence, event) do
    case Admission.offer(sub.admission, event, System.monotonic_time(:millisecond)) do
      {:ok, ticket, admission} ->
        send(sub.owner, {:incident, ticket, fence})
        %{sub | admission: admission, pending: Map.put(sub.pending, ticket, event)}

      {:error, reason, admission} when reason in [:local_cooldown, :queue_full, :busy] ->
        lost(%{sub | admission: admission}, event)

      {:error, _, admission} ->
        %{sub | admission: admission}
    end
  end

  defp snapshot(ring, %{observation_id: id} = t, now) do
    case ring.roots[t.root_id] do
      %{id: ^id} = cut ->
        %{
          events: Ring.events(ring, cut),
          revision: cut.revision,
          wait: max(0, cut.deadline - now),
          removed: cut.removed,
          losses: cut.losses,
          start: cut.start_us
        }

      _ ->
        %{
          events: [],
          revision: Context.id("rev_"),
          wait: 0,
          removed: 1,
          losses: %{pending: 0, dropped: 0},
          start: t.mono_us
        }
    end
  end
end
