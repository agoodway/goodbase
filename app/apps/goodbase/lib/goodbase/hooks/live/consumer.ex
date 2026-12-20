defmodule GoodBase.Hooks.Live.Consumer do
  @moduledoc "Serial local receipt for a permanent handler or a monitored owner."
  use GenServer
  alias GoodBase.Hooks.{DeliveryAdapter, Event, Live, Schema, Signals}
  alias GoodBase.Hooks.Live.Subscription

  @doc "Starts a local receiver."
  def start_link(%{name: name} = state) when not is_nil(name),
    do: GenServer.start_link(__MODULE__, state, name: name)

  def start_link(state), do: GenServer.start_link(__MODULE__, state)

  @impl true
  def init(%{owner: nil} = s) do
    _ = registered?(s)
    {:ok, schedule(s)}
  end

  def init(s), do: {:ok, Map.put(s, :monitor, Process.monitor(s.owner))}

  @impl true
  def handle_call({:ready, key, ref, identity}, {owner, _}, %{owner: owner} = s) do
    {:ok, _} = Registry.register(Subscription, key, {ref, identity})
    {:ok, _} = Registry.register(Subscription, {owner, ref}, key)
    :ok = Phoenix.PubSub.subscribe(s.pubsub, s.topic)
    {:reply, :ok, schedule(Map.put(s, :ref, ref))}
  end

  defp schedule(s) do
    Process.send_after(self(), :check, 5000)
    s
  end

  @impl true
  def handle_info({:DOWN, ref, _, _, _}, %{monitor: ref} = s), do: {:stop, :normal, s}

  def handle_info(:check, s) do
    if registered?(s) and (is_nil(s.owner) or Live.authorized(s) != :revoked),
      do: {:noreply, schedule(s)},
      else: {:stop, :normal, s}
  end

  def handle_info(
        {:goodbase_hooks, 1, topic, %Jido.Signal{type: key} = signal,
         %{account_id: id, audience: audience} = meta},
        %{id: id, key: key, topic: topic, audience: audience} = s
      ) do
    start = System.monotonic_time()
    outcome = receive_signal(s, signal, meta)
    DeliveryAdapter.report(:observe, key, outcome, start)
    if outcome == :revoked and is_pid(s.owner), do: {:stop, :normal, s}, else: {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  defp registered?(s) do
    cond do
      Registry.values(s.pubsub, s.topic, self()) != [] -> true
      is_pid(s.owner) -> false
      true -> Phoenix.PubSub.subscribe(s.pubsub, s.topic) == :ok
    end
  catch
    _, _ -> is_nil(s.owner)
  end

  defp receive_signal(s, signal, meta) do
    d = s.rt.catalog.definitions[s.key]
    handler = if s.target, do: s.target.handler_id, else: "internal.account"

    with true <- is_nil(meta.correlation_id) or is_binary(meta.correlation_id),
         true <- handler in meta.handlers and meta.version === d.version,
         true <- Schema.uuid?(signal.id) and Schema.valid?(signal.data, d.input),
         {:ok, time, 0} <- DateTime.from_iso8601(signal.time),
         e = %Event{
           account_id: s.id,
           key: s.key,
           version: d.version,
           id: signal.id,
           data: signal.data,
           occurred_at: time,
           correlation_id: meta.correlation_id
         },
         true <- Signals.signal(e, d) === signal do
      if busy?(self()) or busy?(s.owner), do: :overload, else: dispatch(s, e, signal)
    else
      _ -> :dropped
    end
  catch
    _, _ -> :dropped
  end

  defp busy?(nil), do: false

  defp busy?(pid),
    do: match?({:message_queue_len, n} when n > 100, Process.info(pid, :message_queue_len))

  defp dispatch(%{owner: nil} = s, e, _) do
    task = Task.Supervisor.async(Live.Tasks, fn -> invoke(s, e) end)

    case Task.yield(task, 5000) || Task.shutdown(task, :brutal_kill) do
      {:ok, :ok} -> :ok
      _ -> :dropped
    end
  end

  defp dispatch(s, e, signal) do
    with :ok <- Live.authorized(s) do
      send(s.owner, {:goodbase_signal, s.ref, signal, %{version: e.version, account_id: s.id}})
      :ok
    end
  end

  defp invoke(s, e) do
    DeliveryAdapter.invoke(s.rt, e, s.target)
  catch
    _, _ -> :dropped
  end
end
