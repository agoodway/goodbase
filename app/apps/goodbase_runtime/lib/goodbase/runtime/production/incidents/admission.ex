defmodule GoodBase.Runtime.Production.Incidents.Admission do
  @moduledoc """
  Pure, single-owner admission before a committed candidate is queued. Keep
  one state per collector generation. Send only the returned ticket and the
  recorder reference, release on dequeue or cancellation, and discard the
  state on lease loss. Durable retries go directly to Incidents.reserve/2.
  """
  alias GoodBase.Runtime.Production.Incidents.Rules

  @opaque t :: map()

  @doc "Starts with an empty queue, local cooldowns and suppression counts."
  @spec new(map()) :: t()
  def new(ctx) do
    %{
      policy: ctx.policy,
      runtime_id: ctx.runtime_id,
      limit: ctx.limits.pending_candidates,
      tickets: MapSet.new(),
      cooldowns: %{},
      drops: %{}
    }
  end

  @doc "Checks local capacity and the two-second cooldown using monotonic milliseconds."
  @spec offer(t(), map(), integer()) :: {:ok, reference(), t()} | {:error, atom(), t()}
  def offer(%{runtime_id: boot} = state, %{runtime_id: boot} = event, now) when is_integer(now) do
    case Rules.match_rule(state.policy, event) do
      {:ok, rule} ->
        key = {event.account_id, rule.id, event.action}
        active = Map.reject(state.cooldowns, fn {_, until} -> until <= now end)
        admit(%{state | cooldowns: active}, key, now)

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  def offer(state, _, _), do: {:error, :invalid_trigger, state}

  defp admit(state, key, now) do
    cond do
      Map.has_key?(state.cooldowns, key) ->
        drop(state, key, :local_cooldown)

      MapSet.size(state.tickets) >= state.limit ->
        drop(state, key, :queue_full)

      map_size(state.cooldowns) >= 128 ->
        drop(state, key, :busy)

      true ->
        ticket = make_ref()

        {:ok, ticket,
         %{
           state
           | tickets: MapSet.put(state.tickets, ticket),
             cooldowns: Map.put(state.cooldowns, key, now + 2000)
         }}
    end
  end

  defp drop(state, {account, rule, _}, reason) do
    drops = Map.update(state.drops, {account, rule, reason}, 1, &(&1 + 1))
    {:error, reason, %{state | drops: drops}}
  end

  @doc "Releases one slot idempotently without clearing the cooldown."
  @spec release(t(), reference()) :: t()
  def release(state, ticket), do: %{state | tickets: MapSet.delete(state.tickets, ticket)}

  @doc "Returns the per-account, rule and reason buckets for the owner's minute flush."
  @spec drain(t()) :: {map(), t()}
  def drain(state), do: {state.drops, %{state | drops: %{}}}
end
