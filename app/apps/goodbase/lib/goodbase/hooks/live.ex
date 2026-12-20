defmodule GoodBase.Hooks.Live do
  @moduledoc "Origin-only PubSub fan-out and monitored, account-scoped observations."
  use Supervisor
  alias GoodBase.Accounts.Scope
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{Context, DeliveryAdapter, Schema, Selection, Target}
  alias GoodBase.Hooks.Live.{Consumer, Subscription}
  alias GoodBase.Repo

  @doc "Starts local observation infrastructure."
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  @impl true
  def init(_) do
    Supervisor.init(
      [
        {Registry, keys: :unique, name: Subscription},
        {Task.Supervisor, name: GoodBase.Hooks.Live.Tasks},
        {DynamicSupervisor, name: GoodBase.Hooks.Live.Subscriptions, strategy: :one_for_one}
      ],
      strategy: :one_for_all
    )
  end

  @doc "Specs for the node-local lifecycle supervisor after PubSub starts."
  @spec children() :: [Supervisor.child_spec()]
  def children, do: [Supervisor.child_spec({__MODULE__, []}, [])]

  @doc "Subscribe the caller using the configured observation policy."
  @spec subscribe(Scope.t(), String.t()) :: {:ok, reference()} | {:error, term()}
  def subscribe(scope, key), do: subscribe(Hooks.runtime(), scope, key, nil)

  @doc "Subscribes through a trusted runtime with an optional pinned live target."
  def subscribe(rt, %Scope{account: %{id: id}} = scope, key, target)
      when is_binary(key) and is_binary(id) and (is_nil(target) or is_struct(target, Target)) do
    if Context.valid?(%Context{scope: scope, account_id: id}, :account) and
         match?({DeliveryAdapter, _}, rt.delivery) do
      state(rt, id, key, target)
      |> Map.merge(%{owner: self(), scope: scope})
      |> Subscription.open()
    else
      {:error, :unauthorized}
    end
  end

  def subscribe(_, _, _, _), do: {:error, :unauthorized}

  @doc "Stop this caller's observation. Old references are harmless."
  @spec unsubscribe(reference()) :: :ok
  def unsubscribe(ref), do: Subscription.close(ref)

  @doc "Permanent local handler spec for a pinned binding or host registration."
  @spec consumer(map(), String.t(), String.t(), Target.t()) :: Supervisor.child_spec()
  def consumer(rt, id, key, target), do: consumer(rt, id, key, target, nil)

  @doc "Builds a named receiver for a lifecycle supervisor."
  @spec consumer(map(), String.t(), String.t(), Target.t(), GenServer.name() | nil) ::
          Supervisor.child_spec()
  def consumer(rt, id, key, target, name) do
    child_id =
      case target.binding do
        nil -> {id, :host, key, target.handler_id}
        b -> {id, b.plugin_id, b.generation, target.handler_id}
      end

    Supervisor.child_spec({Consumer, Map.put(state(rt, id, key, target), :name, name)},
      id: child_id
    )
  end

  defp state(rt, id, key, t) do
    {DeliveryAdapter, config} = rt.delivery
    audience = audience(t)

    %{
      rt: rt,
      pubsub: config.pubsub,
      id: id,
      key: key,
      target: t,
      audience: audience,
      topic: topic(id, audience, key),
      owner: nil
    }
  end

  defp audience(%{binding: %{plugin_id: p, generation: g}}), do: [p, g]
  defp audience(_), do: "host"

  defp topic(id, audience, key) do
    "gb:hooks:v1:" <>
      Enum.map_join([id, audience, key], ":", fn part ->
        Base.url_encode64(Jason.encode!(part), padding: false)
      end)
  end

  @doc "Rechecks the observation policy and any captured binding."
  def authorized(s) do
    with true <- Schema.uuid?(s.id),
         %{kind: :emit} = d <- s.rt.catalog.definitions[s.key],
         true <- policy?(s, d) do
      current(s, d)
    else
      :unavailable -> :unavailable
      _ -> :revoked
    end
  catch
    _, _ -> :unavailable
  end

  defp policy?(%{owner: nil}, _), do: true

  defp policy?(%{rt: %{delivery: {DeliveryAdapter, state}}} = s, d) do
    policy = state.opts[:authorize]

    if d.observation == :account and is_function(policy, 3) do
      case policy.(s.scope, d.key, s.target) do
        {:error, _} -> :unavailable
        decision -> decision == true
      end
    else
      false
    end
  end

  defp current(%{target: nil, owner: pid}, _) when is_pid(pid), do: :ok

  defp current(%{target: %Target{mode: :live} = t} = s, d) do
    with {_, _} = pair <- Selection.restore(s.rt, d, s.id, t),
         :ok <- Selection.current?(s.rt, pair) do
      :ok
    else
      {:error, %{code: :selection_failed}} -> :unavailable
      _ -> :revoked
    end
  end

  defp current(_, _), do: :revoked

  @doc "Registers a single fan-out callback with the outer transaction."
  def after_commit(signal, id, correlation, version, live, pubsub) do
    destinations = Enum.group_by(live, &audience/1, & &1.handler_id)
    start = System.monotonic_time()

    Repo.after_commit(fn ->
      DeliveryAdapter.report(:committed, signal.type, :ok, start, %{
        destinations: map_size(destinations)
      })

      for {audience, handlers} <- destinations do
        meta = %{
          version: version,
          account_id: id,
          correlation_id: correlation,
          audience: audience,
          handlers: handlers
        }

        publish(pubsub, topic(id, audience, signal.type), signal, meta)
      end
    end)
  end

  defp publish(pubsub, topic, signal, meta) do
    start = System.monotonic_time()

    outcome =
      try do
        case Phoenix.PubSub.broadcast(
               pubsub,
               topic,
               {:goodbase_hooks, 1, topic, signal, meta}
             ) do
          :ok -> :accepted
          _ -> :dropped
        end
      catch
        _, _ -> :dropped
      end

    DeliveryAdapter.report(:publish, signal.type, outcome, start)
  end
end
