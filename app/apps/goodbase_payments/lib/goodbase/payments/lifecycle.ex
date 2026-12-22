defmodule GoodBase.Payments.Lifecycle do
  @moduledoc """
  Hooks into `accounts.delete` to refuse account deletion while a live
  subscription exists.

  Register via `config :goodbase, :extra_hook_providers, payments: GoodBase.Payments.Lifecycle`.
  """

  @behaviour GoodBase.Hooks.Provider
  @behaviour GoodBase.Hooks.Callback

  alias GoodBase.Hooks.Handler
  alias GoodBase.Payments

  @impl GoodBase.Hooks.Provider
  @doc "Registers the host `accounts.delete` guard."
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
      }
    ]
  end

  @impl GoodBase.Hooks.Callback
  @doc "Vetoes `accounts.delete` with `{:error, :active_subscription}` while a live subscription exists."
  def call(%{key: "accounts.delete", context: %{account_id: account_id}}, _input)
      when is_binary(account_id) do
    case Payments.live_subscription(account_id) do
      nil -> :ok
      _subscription -> {:error, :active_subscription}
    end
  end

  def call(_invocation, _input), do: :ok
end
