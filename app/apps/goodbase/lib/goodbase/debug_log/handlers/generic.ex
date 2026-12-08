defmodule GoodBase.DebugLog.Handlers.Generic do
  @moduledoc """
  The handler behind `GoodBase.DebugLog.register(capture: [...])`.

  It stores whatever the event carries, as
  `%{"measurements" => ..., "metadata" => ...}`. The sanitizer bounds and
  redacts it like every other entry. `account_id` and `correlation_id` are
  read from the metadata keys of the same name, and the level is `:error`
  for events ending in `:exception` or `:error`.
  """
  @behaviour GoodBase.DebugLog.Handler

  alias GoodBase.DebugLog.Registry

  @impl true
  def events, do: Registry.capture()

  @impl true
  def project(event, measurements, metadata) do
    {:ok,
     %{
       level: level(event),
       account_id: metadata[:account_id],
       correlation_id: metadata[:correlation_id],
       data: %{"measurements" => measurements, "metadata" => metadata}
     }}
  end

  defp level(event) do
    if List.last(event) in [:exception, :error], do: :error, else: :info
  end
end
