defmodule GoodBase.Hooks.DeliveryAdapter do
  @moduledoc "Stages PgFlow runs on the writer connection and publishes only after commit."
  @behaviour GoodBase.Hooks.Delivery
  alias GoodBase.Accounts.Account
  alias GoodBase.Hooks.{DeliverJob, Dispatcher, Live, Router, Signals}
  alias GoodBase.PgFlow.Telemetry
  alias GoodBase.Repo

  @doc "Checks repository ownership and resolves all static routes."
  def compile!(catalog, opts) do
    unless same_repo?(), do: raise(ArgumentError, "hook delivery requires GoodBase.Repo")

    gate = opts[:with_effect]

    if (gate != nil or needs_fence?(catalog)) and not is_function(gate, 3),
      do: raise(ArgumentError, "plugin and rule delivery requires a with_effect/3 gate")

    {__MODULE__,
     %{
       routes: Router.compile!(catalog),
       definitions: catalog.definitions,
       opts: opts,
       snapshot: make_ref(),
       pubsub: Keyword.get(opts, :pubsub, GoodBase.PubSub)
     }}
  end

  defp needs_fence?(catalog) do
    Enum.any?(catalog.actions, fn {_, h} -> h.kind == :emit end) or
      Enum.any?(catalog.handlers, fn {_, handlers} ->
        Enum.any?(handlers, &(&1.kind == :emit and &1.owner != :host))
      end)
  end

  defp same_repo? do
    Application.get_env(:pgflow, :repo) == Repo and
      :persistent_term.get({PgFlow, :repo}, Repo) == Repo and
      Keyword.get(GoodBase.PgFlow.runtime_opts() || [], :repo, Repo) == Repo
  end

  @impl true
  def candidates(d, state), do: Map.fetch!(state.routes, d.key)

  @impl true
  def stage(e, targets, state) do
    start = System.monotonic_time()
    d = Map.fetch!(state.definitions, e.key)

    {durable, live} =
      targets |> Enum.uniq() |> Enum.sort() |> Enum.split_with(&(&1.mode == :durable))

    result =
      with true <-
             Repo.get_dynamic_repo() == Repo and Repo.managed_transaction?() and same_repo?(),
           true <- Enum.uniq_by(durable, &{&1.owner, &1.handler_id}) == durable,
           signal <- Signals.signal(e, d),
           inputs <- Enum.map(durable, &Signals.input(e, d, &1)),
           true <- Enum.all?(inputs, &Signals.bounded?/1),
           :ok <- enqueue(inputs) do
        Live.after_commit(signal, e.account_id, e.correlation_id, e.version, live, state.pubsub)
      else
        _ -> {:error, :invalid_stage}
      end

    report(:stage, e.key, if(result == :ok, do: :provisional, else: :error), start, %{
      durable: length(durable),
      live: length(live)
    })

    result
  end

  @doc "Checks account availability and enters the host effect fence before pinned dispatch."
  def invoke(%{delivery: {__MODULE__, state}} = rt, e, t) do
    case Repo.get(Account, e.account_id) do
      nil ->
        {:error, :stale_binding}

      %Account{status: :active} ->
        deliver = fn -> Dispatcher.deliver(rt, e, t) end

        case state.opts[:with_effect] do
          nil when t.owner == :host -> deliver.()
          nil -> {:error, :unavailable}
          gate -> gate.(e, t, deliver)
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp enqueue(inputs) do
    Enum.reduce_while(inputs, :ok, fn input, _ ->
      case Telemetry.enqueue(DeliverJob, input) do
        {:ok, id} when is_binary(id) -> {:cont, :ok}
        _ -> {:halt, :error}
      end
    end)
  end

  @doc "Reports bounded delivery metrics without event or principal data."
  def report(name, key, outcome, start, extra \\ %{}) do
    :telemetry.execute(
      [:goodbase, :hooks, name],
      Map.merge(%{duration: System.monotonic_time() - start, count: 1}, extra),
      %{key: key, outcome: outcome}
    )
  end
end
