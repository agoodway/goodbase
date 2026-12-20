defmodule GoodBase.DebugLog.EchoHandler do
  @moduledoc """
  Test handler for `[:t, :echo]` that returns `metadata[:result]` as its
  projection result, so a test chooses what `project/3` returns.
  """
  @behaviour GoodBase.DebugLog.Handler

  @impl true
  def events, do: [[:t, :echo]]

  @impl true
  def project(_event, _measurements, metadata), do: metadata[:result]
end
