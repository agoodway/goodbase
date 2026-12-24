defmodule GoodBase.Setup.Step do
  @moduledoc """
  One item on a setup provider's checklist.

  `status` is one of:

    * `:done` - the step is complete
    * `:todo` - the step still needs doing
    * `:blocked` - a person must act outside the app, such as setting an env var
    * `:error` - the check failed
    * `:unknown` - a remote check skipped because `opts[:remote]` is false

  `action` is `nil`, `:auto` (the provider's `run/3` performs it), or
  `{:link, path}`. `detail` is shown to superadmins and saved to the database,
  so it must never hold a secret value.
  """

  @enforce_keys [:id, :label, :status]
  defstruct [:id, :label, :status, :detail, required: true, action: nil]

  @type status :: :done | :todo | :blocked | :error | :unknown
  @type action :: nil | :auto | {:link, String.t()}
  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          status: status(),
          detail: String.t() | nil,
          required: boolean(),
          action: action()
        }
end
