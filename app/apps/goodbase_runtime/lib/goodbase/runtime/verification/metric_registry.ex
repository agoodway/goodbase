defmodule GoodBase.Runtime.Verification.MetricRegistry do
  @moduledoc """
  Closed v1 registry for a single connected LiveView interaction.

  Roots count distinct selector matches. Exceptions include attributed descendants.
  The handler needs one normal stop. Both Repo metrics cover the same synchronous
  completions, including controls and errors, excluding renders and async work.
  Repeat counts groups of at least three successful equal SELECTs per owner and
  Repo under local-v1. The effective Repo set travels in the run environment.
  """

  @type definition :: %{
          unit: String.t(),
          semantics: String.t(),
          source: :observation | :diagnostics,
          population: atom()
        }

  @metrics %{
    "observation.roots" => %{
      unit: "count",
      semantics: "connected-roots.v1",
      source: :observation,
      population: :matching_roots
    },
    "observation.exceptions" => %{
      unit: "count",
      semantics: "attributed-exceptions.v1",
      source: :observation,
      population: :exception_events
    },
    "live_view.handler" => %{
      unit: "us",
      semantics: "handle-event.v1",
      source: :diagnostics,
      population: :callbacks
    },
    "db.queries" => %{
      unit: "count",
      semantics: "sync-completions.v1",
      source: :diagnostics,
      population: :completions
    },
    "db.total" => %{
      unit: "us",
      semantics: "sync-total.v1",
      source: :diagnostics,
      population: :completions
    },
    "db.repeat" => %{
      unit: "count",
      semantics: "local-v1.select-3",
      source: :diagnostics,
      population: :successful_selects
    }
  }

  @doc "All required metric names, including those needing optional diagnostics."
  @spec names() :: [String.t()]
  def names, do: Enum.sort(Map.keys(@metrics))

  @doc "Looks up an exact public metric name without interning caller input."
  @spec fetch(term()) :: {:ok, definition()} | :error
  def fetch(name), do: Map.fetch(@metrics, name)
end
