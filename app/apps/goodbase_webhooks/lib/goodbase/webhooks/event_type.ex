defmodule GoodBase.Webhooks.EventType do
  @moduledoc """
  One webhook event type in the catalog (`GoodBase.Webhooks.Catalog`).

  `name` starts with `"<source key>:"`. `sample` is a string-keyed map that
  encodes to JSON: the `data` of a test event, and the example the settings
  page and the API show.
  """

  @enforce_keys [:name, :label, :description, :sample]
  defstruct [:name, :label, :description, :sample]

  @type t :: %__MODULE__{
          name: String.t(),
          label: String.t(),
          description: String.t(),
          sample: map()
        }
end
