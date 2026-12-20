defmodule GoodBase.Runtime.History.LoggerHandler do
  @moduledoc "OTP Logger callback that leaves the primary level and all existing handlers intact."
  alias GoodBase.Runtime.History.{Capture, Projection}

  @doc "Forwards only the projected line to this attachment's sink."
  @spec log(map(), map()) :: :ok
  def log(event, %{config: table}), do: Capture.emit(table, fn -> Projection.logger(event) end)
end
