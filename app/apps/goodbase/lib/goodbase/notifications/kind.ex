defmodule GoodBase.Notifications.Kind do
  @moduledoc """
  One notification kind in the catalog (`GoodBase.Notifications.Catalog`).

  `name` starts with `"<source key>:"`. `defaults` is the built-in delivery
  per channel: `in_app` is `:immediate` or `:off`, `email` is `:immediate`,
  `:digest` or `:off`. With APNs configured, account kinds can set `push`
  to `:immediate` or `:off` (the default). `permission` is a permission a recipient
  must hold to receive the kind. Set `recheck_inbox?` on sensitive account
  kinds to require that permission for later inbox reads and announcements.
  """

  @enforce_keys [:name, :label, :description, :defaults]
  defstruct [
    :name,
    :label,
    :description,
    :defaults,
    permission: nil,
    recheck_inbox?: false,
    scope: :account,
    email_template: nil
  ]

  @type channel :: atom()
  @type delivery :: :immediate | :digest | :off

  @type t :: %__MODULE__{
          name: String.t(),
          label: String.t(),
          description: String.t(),
          scope: :account | :system,
          email_template: String.t() | nil,
          defaults: %{atom() => delivery()},
          recheck_inbox?: boolean(),
          permission: String.t() | nil
        }
end
