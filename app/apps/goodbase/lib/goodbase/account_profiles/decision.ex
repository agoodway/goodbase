defmodule GoodBase.AccountProfiles.Decision do
  @moduledoc "A resolved value with its exact winning key, layer and validity boundary."
  @derive Jason.Encoder
  defstruct [:key, :value, :source, :source_key, :locked, :revision, :next_transition]
  @type t :: %__MODULE__{}
end
