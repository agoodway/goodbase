defmodule GoodBase.Features do
  @moduledoc """
  What the product does, as features of units, and which operations
  Observability records. Configure it under this module:

      config :goodbase, GoodBase.Features,
        observe: %{"orders.checkout" => false},
        counts: MyObservability.FeatureCounts

  Every operation a unit names is observed unless `observe` turns it off, up
  to `GoodBase.Features.Catalog.limit/0`. `counts` names a
  `GoodBase.Features.Counts` module. `strict` (true in development and test)
  makes catalog mistakes raise; otherwise boot logs and skips them.

  Boot publishes the catalog once. Reads never rebuild it.
  """

  alias GoodBase.Features.{Catalog, Counts}

  @catalog {__MODULE__, :catalog}
  @observed {__MODULE__, :observed}
  @slots {__MODULE__, :slots}

  @doc "Builds the catalog and publishes it with its observed operations."
  @spec publish!(keyword()) :: Catalog.t()
  def publish!(opts \\ []) do
    catalog = Catalog.build(opts)
    :persistent_term.put(@catalog, catalog)
    :persistent_term.put(@observed, catalog.observed)
    :persistent_term.put(@slots, slots(catalog.observed))
    catalog
  end

  @doc "The published catalog, or a freshly built one before boot."
  @spec catalog() :: Catalog.t()
  def catalog, do: :persistent_term.get(@catalog, nil) || Catalog.build()

  @doc """
  Observed operations, `{name, revision}` to a slot from 0 below the limit.
  Empty until boot publishes the catalog. To look one up, use `slot/2`.
  """
  @spec observed() :: %{optional(Catalog.key()) => non_neg_integer()}
  def observed, do: :persistent_term.get(@observed, %{})

  @doc """
  The operation's slot, if it is observed. Copy free, and costs the same
  however many operations are observed, so telemetry handlers can call it.
  """
  @spec slot(String.t(), pos_integer()) :: {:ok, non_neg_integer()} | :error
  def slot(name, revision), do: Map.fetch(:persistent_term.get(@slots, %{}), {name, revision})

  # A map of up to 32 keys compares them one by one. Integer keys, which no
  # {name, revision} equals, pad it to a hashed map.
  defp slots(observed), do: Map.merge(observed, Map.new(0..32, &{&1, nil}))

  @doc "Production counts from the configured provider, if any."
  @spec counts([Catalog.key()], Counts.window()) ::
          {:ok, Counts.result()} | {:error, :not_configured | :unavailable}
  def counts(keys, window) do
    case catalog().counts do
      nil -> {:error, :not_configured}
      provider -> provider.counts(keys, window)
    end
  end
end
