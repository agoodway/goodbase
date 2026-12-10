defmodule GoodBase.Issues.Dispatcher do
  @moduledoc """
  Fans out each normalized `GoodBase.Issues.Event` to both `LocalWriter` and
  `CloudForwarder` independently.

  A failure or disabled state in one sink never prevents the other sink from
  receiving the event.
  """

  alias GoodBase.Issues.{CloudForwarder, Config, Event, LocalWriter}

  @doc """
  Dispatches an event to local storage (when enabled) and GoodIssues Cloud
  (when configured). Always returns `:ok`.
  """
  @spec dispatch(Event.t(), keyword()) :: :ok
  def dispatch(%Event{} = event, opts \\ []) do
    if Config.local_enabled?() do
      _ = LocalWriter.enqueue(event)
    end

    _ = CloudForwarder.forward(event, opts)
    :ok
  end
end
