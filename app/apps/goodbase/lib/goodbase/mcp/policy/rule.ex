defmodule GoodBase.MCP.Policy.Rule do
  @moduledoc "The OAuth scope and the permission (or `nil`) an MCP tool needs."

  @enforce_keys [:scope, :permission]
  defstruct [:scope, :permission]

  @type t :: %__MODULE__{scope: String.t(), permission: String.t() | nil}
end
