defmodule GoodBase.Authorization.RoleTemplate do
  @moduledoc "A product role seeded alongside Owner, Admin and Member on account creation."
  @enforce_keys [:key, :name]
  defstruct [:key, :name, :description, permissions: []]

  @type t :: %__MODULE__{
          key: atom(),
          name: String.t(),
          description: String.t() | nil,
          permissions: [String.t()]
        }
end
