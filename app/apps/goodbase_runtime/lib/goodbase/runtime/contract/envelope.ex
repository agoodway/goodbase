defmodule GoodBase.Runtime.Contract.Envelope do
  @moduledoc """
  V1 producer boundary. Metadata is trusted adapter state with atom keys:
  worktree_id, runtime_id, captured_at (UTC milliseconds) and duration_ms.
  Use nil for unverified handles. Never copy an unverified peer's identity.
  Only trusted error adapters may set profile: :offline or :production.

  Success requires the validated request and the current identity at release.
  Discovery is a CLI aggregate. Reserved names permit typed errors only and
  confer no access. Feature owners add closed projections as capabilities land.
  """

  alias GoodBase.Runtime.Contract.Coverage
  alias GoodBase.Runtime.Contract.Error
  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Contract.Frame
  alias GoodBase.Runtime.Contract.Inspection
  alias GoodBase.Runtime.Contract.Request

  @offline ~w(verify.compare verify.assert)
  @production ~w(nodes observations observation incidents incident)
  @reserved ~w(history.status history.page history.get history.context
                observe.status observe.recent observe.start observe.get observe.stop observe.events
                diagnose trace.plan trace.start trace.status trace.stop trace.read verify.sample verify.freeze)
  @type result :: {:ok, map()} | {:error, map() | :invalid_context}

  @doc "Return a validated, bounded P1 envelope or a sanitized failure with no data."
  @spec success(map(), map(), term(), list()) :: result()
  def success(request, meta, data, gaps \\ []) do
    with :dev_local <- Map.get(meta, :profile, :dev_local),
         {:ok, validated} <- Request.validate(request, meta),
         op = validated["operation"],
         true <- valid?(meta, op, data) and matches?(validated, data),
         {:ok, coverage} <- Coverage.project("local_node", required_gaps(op, data, gaps)),
         {:ok, base} <- common(op, meta, "local_node") do
      bounded(base, data, coverage, meta)
    else
      false -> failure(operation(request), meta, :invalid_projection)
      {:error, code} -> failure(operation(request), meta, code)
      _ -> {:error, :invalid_context}
    end
  end

  defp valid?(meta, op, data) do
    case Map.fetch(Map.get(meta, :features, %{}), op) do
      {:ok, {_, module}} -> module.valid?(op, data)
      :error -> Inspection.valid?(op, data)
    end
  end

  defp required_gaps("overview", %{"build_id" => nil}, gaps) do
    [%{"section" => "build_id", "code" => "unavailable", "count" => nil} | gaps]
  end

  defp required_gaps("history." <> _, %{"coverage" => %{"partial" => true}}, []) do
    [%{"section" => "history", "code" => "unavailable", "count" => nil}]
  end

  defp required_gaps(_, _, gaps), do: gaps

  defp operation(%{"operation" => op}), do: op
  defp operation(_), do: "unknown"

  defp matches?(%{"operation" => "component", "params" => params}, data),
    do: params["id"] == data["id"]

  defp matches?(%{"operation" => "process", "params" => params}, data),
    do: params["id"] == data["process"]["process_id"]

  defp matches?(%{"operation" => "processes", "params" => params}, data),
    do: data["returned"] <= params["limit"]

  defp matches?(%{"operation" => "supervision", "params" => params}, data),
    do: data["returned"] <= params["limit"]

  defp matches?(_, _), do: true

  @doc "Build an aggregate CLI discovery result without selecting a runtime."
  @spec discovery(map(), term(), list()) :: result()
  def discovery(meta, data, gaps \\ []) do
    with :dev_local <- Map.get(meta, :profile, :dev_local),
         true <- Fields.id?(:worktree, meta.worktree_id) and Inspection.valid?("discover", data),
         {:ok, coverage} <- Coverage.project("worktree", gaps),
         {:ok, base} <- common("discover", meta, "worktree") do
      bounded(base, data, coverage, meta)
    else
      _ -> failure("discover", meta, :invalid_projection)
    end
  end

  defp bounded(base, data, coverage, meta) do
    envelope =
      Map.merge(base, %{"ok" => true, "coverage" => coverage, "data" => data, "error" => nil})

    case Frame.encode(:response, envelope) do
      {:ok, _} -> {:ok, envelope}
      {:error, reason} -> failure(base["operation"], meta, reason)
    end
  end

  @doc "Build a no-data failure. Scope follows the adapter operation and verified identity."
  @spec failure(term(), map(), term(), term()) :: {:error, map() | :invalid_context}
  def failure(operation, meta, code, details \\ %{}) do
    op = known(operation, Map.get(meta, :profile, :dev_local))
    meta = verified(meta, code)
    scope = scope(op, meta)

    with {:ok, base} <- common(op, meta, scope) do
      {:error,
       Map.merge(base, %{
         "ok" => false,
         "data" => nil,
         "error" => Error.project(op, code, details),
         "coverage" => %{
           "scope" => scope,
           "complete" => false,
           "truncated" => false,
           "gaps" => []
         }
       })}
    end
  end

  defp verified(meta, :stale_instance), do: Map.put(meta, :runtime_id, nil)

  defp verified(meta, :identity_mismatch),
    do: Map.merge(meta, %{worktree_id: nil, runtime_id: nil})

  defp verified(meta, _), do: meta

  defp known(op, :offline) when op in @offline, do: op
  defp known(op, :production) when op in @production, do: op
  defp known(op, :dev_local) when op in @reserved or op in ["hello", "discover"], do: op
  defp known(op, :dev_local), do: if(op in Request.operations(), do: op, else: "unknown")
  defp known(_, _), do: "unknown"

  defp scope(_, %{profile: :offline}), do: "offline"
  defp scope("unknown", %{profile: :production}), do: "production_directory"
  defp scope("nodes", _), do: "production_directory"
  defp scope(op, _) when op in ~w(incidents incident), do: "production_incident"
  defp scope(op, _) when op in ~w(observations observation), do: "production_node"
  defp scope("discover", _), do: "worktree"
  defp scope(_, %{runtime_id: nil}), do: "worktree"
  defp scope(_, _), do: "local_node"

  defp common(op, meta, scope) do
    tree = if scope in ["worktree", "local_node"], do: meta.worktree_id
    runtime = if scope in ["local_node", "production_node"], do: meta.runtime_id

    if valid_identity?(scope, tree, runtime) and Fields.timestamp?(meta.captured_at) and
         Fields.count?(meta.duration_ms) do
      base = %{
        "version" => 1,
        "operation" => op,
        "worktree_id" => tree,
        "runtime_id" => runtime,
        "captured_at" => meta.captured_at,
        "duration_ms" => meta.duration_ms,
        "redaction" => "summary_v1"
      }

      if Map.get(meta, :profile) == :production,
        do: {:ok, Map.put(base, "profile", "production")},
        else: {:ok, base}
    else
      {:error, :invalid_context}
    end
  end

  defp valid_identity?("local_node", tree, runtime),
    do: Fields.id?(:worktree, tree) and Fields.id?(:runtime, runtime)

  defp valid_identity?("worktree", tree, nil), do: is_nil(tree) or Fields.id?(:worktree, tree)

  defp valid_identity?("production_node", nil, runtime),
    do: is_nil(runtime) or Fields.id?(:runtime, runtime)

  defp valid_identity?(_, nil, nil), do: true
end
