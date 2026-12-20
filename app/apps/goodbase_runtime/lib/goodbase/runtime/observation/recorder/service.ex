defmodule GoodBase.Runtime.Observation.Recorder.Service do
  @moduledoc "Generation child specs and epoch-local handles for authorized readers."

  alias GoodBase.Runtime.Identity
  alias GoodBase.Runtime.Observation.{Attachments, Cuts, Emitter, Jobs, Repo, Store, Views}
  alias GoodBase.Runtime.Observation.Emitter.Projection

  @doc "Returns child specs in startup order, with the store first and the session owner last."
  @spec children(keyword()) :: [Supervisor.child_spec() | tuple()]
  def children(opts) do
    [
      {Store, Keyword.get(opts, :store, [])},
      %{id: Views, start: {__MODULE__, :views, [opts]}},
      %{id: Emitter, start: {__MODULE__, :emitter, [opts]}}
    ] ++
      attachments(opts) ++
      [
        %{id: Cuts, start: {__MODULE__, :cuts, [opts]}}
      ]
  end

  defp attachments(opts) do
    if config = opts[:attachments], do: [{Attachments, config}], else: []
  end

  @doc "Starts view tracking with the current runtime identity, store epoch and approved labels."
  @spec views(keyword()) :: GenServer.on_start()
  def views(opts) do
    with {:ok, identity} <- Identity.current(Keyword.get(opts, :identity, Identity)),
         {:ok, ingress} <- Store.ingress(),
         {:ok, config} <- Projection.config(options(opts), ingress) do
      Views.start_link(
        enabled: true,
        runtime_id: identity.runtime_id,
        epoch: ingress.epoch,
        origin_native: ingress.origin_native,
        labels: config.labels,
        target_lost: &Cuts.target_lost(Cuts.Arms, ingress.epoch, &1),
        open: &Cuts.open/2,
        get: &Cuts.get/2
      )
    else
      _ -> {:error, :disabled}
    end
  end

  @doc "Starts event collection with callbacks from the running view tracker and configured adapters."
  @spec emitter(keyword()) :: GenServer.on_start()
  def emitter(opts) do
    hooks = Views.callbacks(Views.handle())

    opts
    |> options()
    |> Keyword.merge(Map.to_list(hooks))
    |> Keyword.merge(Keyword.take(opts, [:repo, :render, :source_entries]))
    |> Keyword.put_new(:repo, Repo.callback())
    |> Keyword.put(:jobs, Jobs.callback())
    |> Emitter.start_link()
  end

  defp options(opts) do
    labels =
      Map.put_new(
        Keyword.get(opts, :labels, %{}),
        {"db.query", "repo"},
        MapSet.new(["GoodBase.Repo"])
      )

    [
      labels: labels,
      domains: Keyword.get(opts, :domains, %{}),
      store: Store,
      claim: &Cuts.claim/1
    ]
  end

  @doc "Starts the session owner with the active sources and view liveness checks for this epoch."
  @spec cuts(keyword()) :: GenServer.on_start()
  def cuts(opts) do
    views = Views.handle()
    {:ok, ingress} = Store.ingress()
    {:ok, config} = Projection.config(options(opts), ingress)

    recorder = %{
      views: views,
      labels: Map.merge(config.labels, Jobs.labels()),
      limits: limits(opts),
      anchor: ingress.anchor_utc,
      origin: ingress.origin_native
    }

    Cuts.start_link(
      runtime_id: Views.runtime_id(views),
      store: Store,
      attachments: if(opts[:attachments], do: Attachments),
      enabled: Emitter.health().enabled,
      recorder: recorder,
      live?: &Views.live?(views, ingress.epoch, &1)
    )
  end

  defp limits(opts) do
    store = Keyword.get(opts, :store, [])

    %{
      "records" => Keyword.get(store, :max_count, 10_000),
      "bytes" => Keyword.get(store, :max_bytes, 8_388_608),
      "age_us" => Keyword.get(store, :max_age_us, 300_000_000),
      "ingress" => Keyword.get(store, :capacity, 512),
      "event_bytes" => 2048,
      "active" => 16,
      "sessions" => 64,
      "bindings" => 256,
      "page" => 200,
      "examined" => 2000,
      "response_bytes" => 65_536,
      "controls" => 4
    }
  end

  @doc "Returns recorder handles only when the session owner and store agree on the epoch."
  @spec current() :: {:ok, map()} | {:error, atom()}
  def current do
    with [{:generation, runtime, epoch, %{views: _} = recorder}] <- :ets.lookup(Cuts, :generation),
         {:ok, %{epoch: ^epoch}} <- Store.ingress() do
      {:ok, Map.merge(recorder, %{runtime_id: runtime, epoch: epoch})}
    else
      _ -> {:error, :recorder_restarted}
    end
  rescue
    ArgumentError -> {:error, :disabled}
  end
end
