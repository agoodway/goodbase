defmodule GoodBase.Payments.Lifecycle do
  @moduledoc """
  Registers GoodBase account lifecycle hooks for billing:

  - `accounts.delete` (`:action`) — refuses account deletion while a live subscription exists
  - `accounts.member.invite` and `accounts.member.unlock` (`:check`) — enforces seat caps on `seats: :capped` plans
  - `accounts.member.{invited,removed,locked,unlocked}` (`:emit`, durable) — enqueues `GoodBase.Payments.SeatSyncJob`

  Register via `config :goodbase, :extra_hook_providers, payments: GoodBase.Payments.Lifecycle`.
  """

  @behaviour GoodBase.Hooks.Provider
  @behaviour GoodBase.Hooks.Callback

  alias GoodBase.Hooks.Handler
  alias GoodBase.Payments
  alias GoodBase.Payments.Seats

  @seat_sync_events [
    {"accounts.member.invited", "invited"},
    {"accounts.member.removed", "removed"},
    {"accounts.member.locked", "locked"},
    {"accounts.member.unlocked", "unlocked"}
  ]

  @impl GoodBase.Hooks.Provider
  @doc "Registers the host account-deletion, seat-cap, and seat-sync hooks."
  @spec handlers() :: [Handler.t()]
  def handlers do
    [
      %Handler{
        key: "accounts.delete",
        id: "payments.active_subscription",
        version: 1,
        kind: :action,
        owner: :host,
        priority: 10,
        callback: __MODULE__
      },
      %Handler{
        key: "accounts.member.invite",
        id: "payments.seat_cap.invite",
        version: 1,
        kind: :check,
        owner: :host,
        priority: 20,
        callback: __MODULE__
      },
      %Handler{
        key: "accounts.member.unlock",
        id: "payments.seat_cap.unlock",
        version: 1,
        kind: :check,
        owner: :host,
        priority: 20,
        callback: __MODULE__
      }
    ] ++ seat_sync_handlers()
  end

  @impl GoodBase.Hooks.Callback
  @doc "Evaluates synchronous billing checks on account deletion, invites, and unlocks."
  def call(%{key: "accounts.delete", context: %{account_id: account_id}}, _input)
      when is_binary(account_id) do
    case Payments.live_subscription(account_id) do
      nil -> :ok
      _subscription -> {:error, :active_subscription}
    end
  end

  def call(%{key: key, context: %{account_id: account_id}}, _input)
      when key in ["accounts.member.invite", "accounts.member.unlock"] and is_binary(account_id) do
    Seats.check_seat_capacity(account_id)
  end

  def call(_invocation, _input), do: :ok

  defp seat_sync_handlers do
    for {key, suffix} <- @seat_sync_events do
      %Handler{
        key: key,
        id: "payments.seat_sync." <> suffix,
        version: 1,
        kind: :emit,
        owner: :host,
        mode: :durable,
        callback: Seats
      }
    end
  end
end
