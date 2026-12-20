defmodule GoodBase.HooksFixtures.Peer do
  @moduledoc false
  alias GoodBase.Hooks.{DeliverJob, Live}

  def allow(_, _, _), do: true

  def observe(parent, rt, scope, key) do
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
    {:ok, _} = Application.ensure_all_started(:jido_signal)

    {:ok, _} =
      Supervisor.start_link([{Phoenix.PubSub, name: GoodBase.PubSub} | Live.children()],
        strategy: :one_for_one
      )

    {:ok, ref} = Live.subscribe(rt, scope, key, nil)
    send(parent, :ready)
    forward(parent, ref)
  end

  defp forward(parent, ref) do
    receive do
      {:goodbase_signal, ^ref, signal, _} ->
        send(parent, {:remote, signal.id})
        forward(parent, ref)
    end
  end

  def handle(_, target) do
    meta = DeliverJob.execution()
    send(Process.whereis(__MODULE__), {target.handler_id, meta.attempt, meta.effect_key})

    case {target.handler_id, meta.attempt} do
      {"retry", n} when n < 3 ->
        {:error, :temporary}

      {"exhaust", _} ->
        {:error, :temporary}

      {"reject", _} ->
        {:error, {:reject, :forbidden}}

      {"timeout", 1} ->
        send(Process.whereis(__MODULE__), {:waiting, self()})

        receive do
          :unexpected -> :ok
        end

      _ ->
        :ok
    end
  end
end
