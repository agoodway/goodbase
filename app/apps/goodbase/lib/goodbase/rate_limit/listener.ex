defmodule GoodBase.RateLimit.Listener do
  @moduledoc """
  Subscribes to `GoodBase.PubSub` and replays remote rate-limit increments
  into the local ETS store.
  """
  use GenServer

  alias GoodBase.RateLimit.Store

  @doc """
  Starts the listener and subscribes it to the configured PubSub topic.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl GenServer
  def init(opts) do
    pubsub = Keyword.get(opts, :pubsub, GoodBase.PubSub)
    topic = Keyword.fetch!(opts, :topic)
    store = Keyword.get(opts, :store, Store)

    :ok = Phoenix.PubSub.subscribe(pubsub, topic)
    {:ok, %{store: store}}
  end

  @impl GenServer
  def handle_info({:inc, origin, key, scale, increment}, state) do
    if origin != node() do
      _count = state.store.inc(key, scale, increment)
    end

    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}
end
