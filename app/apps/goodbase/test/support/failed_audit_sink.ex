defmodule GoodBase.FailedAuditSink do
  @moduledoc false
  @behaviour GoodBase.Audit.Sink
  def enabled?, do: true
  def mode, do: :sync
  def deliver(_), do: {:error, :offline}
end
