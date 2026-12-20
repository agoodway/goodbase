defmodule GoodBase.Hooks.Live.Subscription do
  @moduledoc "Owner-scoped monitor and readiness handshake."
  alias GoodBase.Hooks.Live
  alias GoodBase.Hooks.Live.Consumer

  @doc "Reuses a healthy subscription only for the same authorization context."
  def open(state) do
    key = {self(), state.topic, state.target && state.target.handler_id}

    {_, config} = state.rt.delivery

    identity =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({state.scope, state.target, config.snapshot}, [:deterministic])
      )

    existing = existing_ref(key, identity)

    case Live.authorized(state) do
      :ok when is_reference(existing) -> {:ok, existing}
      :ok -> start(state, key, identity)
      :unavailable -> {:error, :unavailable}
      :revoked -> {:error, :unauthorized}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp existing_ref(key, identity) do
    case Registry.lookup(__MODULE__, key) do
      [{pid, {ref, ^identity}}] -> if Process.alive?(pid), do: ref
      [{_, {ref, _}}] -> close(ref)
      [] -> nil
    end
  end

  defp start(state, key, identity) do
    spec = Supervisor.child_spec({Consumer, state}, restart: :temporary)

    case DynamicSupervisor.start_child(Live.Subscriptions, spec) do
      {:ok, pid} -> ready(pid, key, identity)
      _ -> {:error, :unavailable}
    end
  end

  defp ready(pid, key, identity) do
    ref = Process.monitor(pid)

    try do
      :ok = GenServer.call(pid, {:ready, key, ref, identity})
      {:ok, ref}
    catch
      :exit, _ ->
        Process.demonitor(ref, [:flush])
        DynamicSupervisor.terminate_child(Live.Subscriptions, pid)
        {:error, :unavailable}
    end
  end

  @doc "Stops only a subscription owned by this process."
  def close(ref) do
    case Registry.lookup(__MODULE__, {self(), ref}) do
      [{pid, _}] ->
        GenServer.stop(pid, :normal)
        Process.demonitor(ref, [:flush])

      [] ->
        :ok
    end

    :ok
  rescue
    ArgumentError -> :ok
  catch
    :exit, _ -> :ok
  end
end
