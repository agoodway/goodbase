defmodule GoodBase.Audit.Sinks.GoodAudit do
  @moduledoc "The default asynchronous GoodAudit Cloud sink."
  @behaviour GoodBase.Audit.Sink
  alias GoodBase.Audit

  @impl true
  def mode, do: :async

  @impl true
  def enabled? do
    config = Application.get_env(:goodbase, Audit, [])
    Enum.all?([config[:api_key], config[:base_url]], &(is_binary(&1) and &1 != ""))
  end

  @impl true
  def deliver(entry) do
    with {:ok, _} <- Audit.deliver(entry), do: :ok
  end
end
