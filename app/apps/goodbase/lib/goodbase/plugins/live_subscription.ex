defmodule GoodBase.Plugins.LiveSubscription do
  @moduledoc "Adapts a reconciled account generation to a supervised PubSub consumer."
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{Live, Target}

  @doc "Builds a temporary consumer so the reconciler owns retries and retirement."
  @spec child_spec(tuple()) :: Supervisor.child_spec()
  def child_spec({binding, id, name}) do
    rt = Hooks.runtime()
    owner = binding.plugin_id
    handler = Map.fetch!(rt.plugins.handlers, {owner, id})
    target = %Target{owner: {:plugin, owner}, handler_id: id, mode: :live, binding: binding}

    Live.consumer(rt, binding.account_id, handler.key, target, name)
    |> Supervisor.child_spec(restart: :temporary)
  end
end
