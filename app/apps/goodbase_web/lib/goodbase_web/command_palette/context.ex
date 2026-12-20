defmodule GoodBaseWeb.CommandPalette.Context do
  @moduledoc """
  Request context passed to every `GoodBaseWeb.CommandPalette.Provider`
  callback and command `run` function.

  Providers should inspect `:scope` and `:account` to decide which entries a
  user may see or execute. Callbacks take this struct so new fields can be
  added later without changing provider function heads.
  """

  alias GoodBase.Accounts.{Account, Scope}

  @enforce_keys [:scope]
  defstruct [:scope, account: nil]

  @type t :: %__MODULE__{
          scope: Scope.t(),
          account: Account.t() | nil
        }
end
