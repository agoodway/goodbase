defmodule GoodBase.FeatureFlags.Group do
  @moduledoc """
  A named caller segment evaluated in memory against a `GoodBase.Accounts.Scope`.

  Matchers must be pure functions of arity 1 and must tolerate partial scopes
  (where `user` or `account` may be `nil`).
  """

  alias GoodBase.Accounts.Scope

  @enforce_keys [:key, :label, :match]
  defstruct [:key, :label, :description, :match]

  @type t :: %__MODULE__{
          key: String.t(),
          label: String.t(),
          description: String.t() | nil,
          match: (Scope.t() -> boolean())
        }
end
