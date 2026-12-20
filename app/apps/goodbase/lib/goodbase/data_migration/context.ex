defmodule GoodBase.DataMigration.Context do
  @moduledoc """
  One global batch. Cross-account migrations keep account position in the cursor.
  Reconcilers call with_claim/2 around each local mutation, never around remote I/O.
  """
  alias GoodBase.DataMigration.Store
  @enforce_keys [:claim, :run, :definition, :intent]
  defstruct @enforce_keys
  @type t :: %__MODULE__{}

  @doc "Fence a tagged database operation against takeover and deployment changes."
  @spec with_claim(t(), (map() -> Store.result(a))) :: Store.result(a) when a: var
  def with_claim(context, fun), do: Store.renew(context.claim, fun)
end
