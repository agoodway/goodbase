defmodule GoodBase.Workloads do
  @moduledoc """
  Selects conditional children at boot and discovers live workload providers.

  `GOODBASE_WORKLOADS` defaults to `all`. Use `none` or a comma-separated
  list of `app` and `app:name` selectors. An app selector includes all its
  declared names. A named selector selects only that workload. Selection
  neither starts disabled features nor advertises providers.

  Providers register when ready and leave when they unregister or exit.
  Discovery matches an app or `{app, name}` exactly, regardless of selection.
  Subscriptions return a snapshot followed by `{ref, :join, key, pids}` or
  `{ref, :leave, key, pids}` messages to the subscriber.
  """

  alias GoodBase.Workloads.{Catalog, Discovery}

  @doc "Resolves the runtime selector before GoodBase starts its supervision tree."
  @spec configure!() :: :ok
  def configure! do
    selector = Application.get_env(:goodbase, :workload_selector) || "all"
    commit!(select!(Catalog.list(), selector))
  end

  @doc "Resolves a selector without publishing or starting children."
  @spec select!([Discovery.key()], String.t()) :: MapSet.t()
  def select!(keys, selector) do
    GoodBase.Extensions.unique!(keys, :workload)

    case selector |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.uniq() do
      ["all"] -> MapSet.new(keys)
      ["none"] -> MapSet.new()
      tokens -> select!(tokens, keys, selector)
    end
  end

  @doc "Commits a validated selection before supervision starts."
  @spec commit!(MapSet.t()) :: :ok
  def commit!(%MapSet{} = selected),
    do: Application.put_env(:goodbase, :selected_workloads, selected)

  @doc "Whether the app's own workload is selected."
  @spec enabled?(atom()) :: boolean()
  def enabled?(app) when is_atom(app), do: MapSet.member?(selected(), app)

  @doc "Whether this named workload is selected."
  @spec enabled?(atom(), atom()) :: boolean()
  def enabled?(app, name), do: MapSet.member?(selected(), {app, name})

  @doc "Keeps the supplied children only for a selected app workload."
  @spec children(atom(), list()) :: list()
  def children(app, specs), do: if(enabled?(app), do: specs, else: [])

  @doc "Keeps the supplied children only for a selected named workload."
  @spec children(atom(), atom(), list()) :: list()
  def children(app, name, specs), do: if(enabled?(app, name), do: specs, else: [])

  @doc "Advertises the caller as an app provider."
  @spec register(atom()) :: :ok
  defdelegate register(app), to: Discovery

  @doc "Advertises the caller as a named workload provider."
  @spec register(atom(), atom()) :: :ok
  def register(app, name), do: Discovery.register({app, name})

  @doc "Withdraws the caller's app registration."
  @spec unregister(atom()) :: :ok
  defdelegate unregister(app), to: Discovery

  @doc "Withdraws the caller's named workload registration."
  @spec unregister(atom(), atom()) :: :ok
  def unregister(app, name), do: Discovery.unregister({app, name})

  @doc "Whether the app has a local provider."
  @spec registered?(atom()) :: boolean()
  defdelegate registered?(app), to: Discovery

  @doc "Whether the named workload has a local provider."
  @spec registered?(atom(), atom()) :: boolean()
  def registered?(app, name), do: Discovery.registered?({app, name})

  @doc "Whether the app has a provider here or on a visible peer."
  @spec available?(atom()) :: boolean()
  defdelegate available?(app), to: Discovery

  @doc "Whether the named workload has a provider here or on a visible peer."
  @spec available?(atom(), atom()) :: boolean()
  def available?(app, name), do: Discovery.available?({app, name})

  @doc "Lists visible app providers."
  @spec members(atom()) :: [pid()]
  defdelegate members(app), to: Discovery

  @doc "Lists visible providers of the named workload."
  @spec members(atom(), atom()) :: [pid()]
  def members(app, name), do: Discovery.members({app, name})

  @doc "Lists distinct nodes providing the app."
  @spec nodes(atom()) :: [node()]
  defdelegate nodes(app), to: Discovery

  @doc "Lists distinct nodes providing the named workload."
  @spec nodes(atom(), atom()) :: [node()]
  def nodes(app, name), do: Discovery.nodes({app, name})

  @doc """
  Reads boot selections for this node and connected peers in one bounded
  cluster call. Pass previously seen nodes to retain disconnected peers as
  `:unknown` without trying to reconnect. An empty set means selected none.
  Use this for operator inspection, never to route work.
  """
  @spec selected_by_node([node()]) :: %{node() => MapSet.t(Discovery.key()) | :unknown}
  def selected_by_node(previous \\ []) do
    peers = Node.list()

    results =
      :erpc.multicall(peers, Application, :get_env, [:goodbase, :selected_workloads], 1000)

    selections = Map.new(previous, &{&1, :unknown}) |> Map.put(node(), selected())

    Enum.reduce(Enum.zip(peers, results), selections, fn
      {peer, {:ok, %MapSet{} = keys}}, acc -> Map.put(acc, peer, keys)
      {peer, _}, acc -> Map.put(acc, peer, :unknown)
    end)
  end

  @doc "Returns visible providers by exact key from the local scope without keeping a subscription."
  @spec providers() :: %{optional(Discovery.key()) => [pid()]}
  def providers do
    {ref, snapshot} = subscribe()
    unsubscribe(ref)
    snapshot
  end

  @doc "Subscribes to all workloads and returns visible providers by key."
  @spec subscribe() :: {reference(), %{optional(Discovery.key()) => [pid()]}}
  defdelegate subscribe(), to: Discovery

  @doc "Subscribes to the app alone and returns its visible providers."
  @spec subscribe(atom()) :: {reference(), [pid()]}
  defdelegate subscribe(app), to: Discovery

  @doc "Subscribes to the named workload and returns its visible providers."
  @spec subscribe(atom(), atom()) :: {reference(), [pid()]}
  def subscribe(app, name), do: Discovery.subscribe({app, name})

  @doc "Stops a subscription and flushes pending messages for that reference."
  @spec unsubscribe(reference()) :: :ok | false
  defdelegate unsubscribe(ref), to: Discovery

  defp selected, do: Application.fetch_env!(:goodbase, :selected_workloads)

  defp select!(tokens, keys, selector) do
    index =
      Enum.reduce(keys, %{}, fn
        {app, name} = key, acc ->
          acc
          |> Map.put("#{app}:#{name}", [key])
          |> Map.update(Atom.to_string(app), [key], &[key | &1])

        app, acc ->
          Map.update(acc, Atom.to_string(app), [app], &[app | &1])
      end)

    for token <- tokens, key <- resolve!(index, token, selector), into: MapSet.new(), do: key
  end

  defp resolve!(index, token, selector) do
    if token in ["", "all", "none"] or not Map.has_key?(index, token) do
      raise ArgumentError, "invalid GOODBASE_WORKLOADS=#{inspect(selector)}: #{inspect(token)}"
    end

    Map.fetch!(index, token)
  end
end
