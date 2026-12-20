defmodule GoodBase.WebMCP.Provider do
  @moduledoc """
  Supplies explicitly configured browser tools. Validate domain
  constraints and return only the visible projection as a string-keyed JSON object.
  Keep tools/0 deterministic and safe during boot. Delegate call/3 to the same
  account-scoped context operation used by the ordinary UI. Confirmed writes
  run in the receipt transaction. Never perform external effects before commit.
  """
  alias GoodBase.Accounts.Scope

  @type tool :: %{
          name: String.t(),
          description: String.t(),
          input_schema: map(),
          permission: String.t(),
          read_only: boolean()
        }
  @callback tools() :: [tool()]
  @callback call(String.t(), map(), Scope.t()) ::
              {:ok, map()} | {:error, :invalid | :unavailable | :failed}
end
