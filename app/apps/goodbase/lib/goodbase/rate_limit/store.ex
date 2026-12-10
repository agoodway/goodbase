defmodule GoodBase.RateLimit.Store do
  @moduledoc false
  use Hammer, backend: :ets
end
