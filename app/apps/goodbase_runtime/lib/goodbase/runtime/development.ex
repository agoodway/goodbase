defmodule GoodBase.Runtime.Development do
  @moduledoc "Supervised local Runtime services in dependency order."

  alias GoodBase.Runtime

  alias GoodBase.Runtime.{
    Catalog,
    Diagnostics,
    Dispatch,
    Generation,
    History,
    Identity,
    Inspection,
    Observation,
    ProcessRefs,
    Tracing
  }

  alias GoodBase.Runtime.Local.Listener
  alias GoodBase.Runtime.Verification.Sample

  @doc "Bind local services to the same generation before opening the listener."
  @spec children(map()) :: [{module(), keyword()}]
  def children(labels \\ %{}) do
    history? =
      Runtime.Local.build?() and Application.get_env(:goodbase_runtime, :history_enabled, false)

    history = if history?, do: [History.Store, History.Capture], else: []
    grants = if history?, do: [{"history.v1", History}], else: []
    trace = Tracing.composition()

    observation =
      trace.observation
      |> Keyword.merge(repo: :local_equality, render: true, labels: labels)
      |> Keyword.merge(Diagnostics.source_options())

    features = [
      {"observation.v1", Observation},
      {"diagnostics.v1", Diagnostics},
      {"verification.v1", Sample}
    ]

    [
      {Generation,
       identity: [Identity],
       process_refs: [ProcessRefs],
       workers: [
         {Task.Supervisor, name: Runtime.Workers},
         Catalog,
         {Dispatch,
          features: features ++ trace.features ++ grants,
          inspection: &Inspection.handle/3,
          catalog: &Catalog.handle/3,
          component_count: &Catalog.count/0,
          identify: &ProcessRefs.identify/1,
          resolve: &ProcessRefs.resolve/2}
       ],
       observation: Observation.children(observation),
       tracing: trace.children,
       history: history,
       listener: [
         {Listener, identity: &Identity.current/0, dispatch_local: &Runtime.dispatch_local/1}
       ]}
    ]
  end
end
