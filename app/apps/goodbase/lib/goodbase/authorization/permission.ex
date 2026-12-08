defmodule GoodBase.Authorization.Permission do
  @moduledoc """
  A single permission in the catalog. A permission is held or not; it has no options.

  `default_roles` lists which seeded roles (besides Owner, which holds everything)
  receive it when an account is created.
  """

  @enforce_keys [:name, :description]
  defstruct [:name, :description, default_roles: []]

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          default_roles: [:admin | :member]
        }
end
