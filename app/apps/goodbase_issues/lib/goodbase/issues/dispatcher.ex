defmodule GoodBase.Issues.Dispatcher do
  @moduledoc """
  Fans out each normalized `GoodBase.Issues.Event` to both `LocalWriter` and
  `CloudForwarder` independently.

  A failure or disabled state in one sink never prevents the other sink from
  receiving the event.
  """

  alias GoodBase.Issues.{CloudForwarder, Config, Event, LocalWriter}
  alias GoodBase.Issues.Otel.TraceId

  @doc """
  Dispatches an event to local storage (when enabled) and GoodIssues Cloud
  (when configured). Automatically attaches the active OpenTelemetry `trace_id`
  when none was explicitly provided. Always returns `:ok`.
  """
  @spec dispatch(Event.t(), keyword()) :: :ok
  def dispatch(%Event{} = event, opts \\ []) do
    event = maybe_attach_trace_id(event)

    if Config.local_enabled?() do
      _ = LocalWriter.enqueue(event)
    end

    _ = CloudForwarder.forward(event, opts)
    :ok
  end

  defp maybe_attach_trace_id(%Event{trace_id: trace_id} = event)
       when is_binary(trace_id) and trace_id != "",
       do: event

  defp maybe_attach_trace_id(%Event{} = event) do
    %{event | trace_id: TraceId.from_span_context()}
  end
end
