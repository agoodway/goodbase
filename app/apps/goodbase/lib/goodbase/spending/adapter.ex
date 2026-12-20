defmodule GoodBase.Spending.Adapter do
  @moduledoc """
  Contract for one provider request. Authorization and bounding run under the
  ledger lock and must use local state only. Sending and optional read-only
  lookup run outside transactions. Ambiguous evidence always returns unknown.
  """
  @type quantities :: %{required(String.t()) => non_neg_integer()}
  @type result ::
          {:confirmed, term(), quantities(), String.t()}
          | {:unbilled, String.t()}
          | {:unknown, String.t() | nil}
  @callback authorize(GoodBase.Accounts.Scope.t(), Ecto.UUID.t()) :: :ok | {:error, term()}
  @callback bound(term(), map()) :: {:ok, quantities()} | {:error, term()}
  @callback send_once(
              term(),
              %{
                required(:maximum) => quantities(),
                required(:timeout) => pos_integer(),
                optional(atom()) => term()
              },
              Ecto.UUID.t()
            ) :: result()
  @callback lookup(Ecto.UUID.t()) :: result()
  @optional_callbacks lookup: 1
end
