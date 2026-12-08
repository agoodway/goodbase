defmodule GoodBase.Notifications.Kind do
  @moduledoc """
  One notification kind in the catalog (`GoodBase.Notifications.Catalog`).

  `name` starts with `"<source key>:"`. `defaults` is the built-in delivery
  per channel: `in_app` is `:immediate` or `:off`, `email` is `:immediate`,
  `:digest` or `:off`. `permission`, when set, is a permission a recipient
  must hold to receive the kind.
  """

  @enforce_keys [:name, :label, :description, :defaults]
  defstruct [:name, :label, :description, :defaults, permission: nil]

  @type channel :: :in_app | :email
  @type delivery :: :immediate | :digest | :off

  @type t :: %__MODULE__{
          name: String.t(),
          label: String.t(),
          description: String.t(),
          defaults: %{in_app: :immediate | :off, email: delivery()},
          permission: String.t() | nil
        }
end
