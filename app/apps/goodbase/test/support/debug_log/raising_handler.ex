defmodule GoodBase.DebugLog.RaisingHandler do
  @moduledoc """
  Test handler whose `project/3` always raises, for `[:t, :raise]`.
  """
  @behaviour GoodBase.DebugLog.Handler

  @impl true
  def events, do: [[:t, :raise]]

  @impl true
  def project(_event, _measurements, _metadata), do: raise("projection failed")
end
