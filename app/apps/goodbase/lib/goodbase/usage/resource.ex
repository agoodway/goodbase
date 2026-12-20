defmodule GoodBase.Usage.Resource do
  @moduledoc """
  Authoritative resource count. Query the same Repo as the mutation so the
  post-mutation query sees all writes before the transaction commits.
  """
  @callback count(Ecto.UUID.t()) :: non_neg_integer()

  @doc "Count a preview batch in one grouped query. Omitted accounts have zero resources."
  @callback counts([Ecto.UUID.t()]) :: %{optional(Ecto.UUID.t()) => non_neg_integer()}
end
