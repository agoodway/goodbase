defmodule GoodBase.Templates.Part do
  @moduledoc """
  Describes one editable Liquid part of a template kind (such as `:subject`,
  `:text_body`, `:html_body`, or `:body`).
  """

  @enforce_keys [:name, :label]
  defstruct [
    :name,
    :label,
    :help,
    :validate,
    input: :textarea,
    rows: 14,
    required: true,
    max_length: 100_000,
    escape: :none
  ]

  @type validator :: (String.t() -> {:ok, String.t()} | {:error, atom(), String.t()})

  @type t :: %__MODULE__{
          name: atom(),
          label: String.t(),
          help: String.t() | nil,
          validate: validator() | nil,
          input: :text | :textarea,
          rows: pos_integer(),
          required: boolean(),
          max_length: pos_integer(),
          escape: :html | :none
        }
end
