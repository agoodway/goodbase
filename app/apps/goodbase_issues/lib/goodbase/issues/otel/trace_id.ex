defmodule GoodBase.Issues.Otel.TraceId do
  @moduledoc """
  Extracts and formats the active OpenTelemetry trace ID for correlating local
  errors, cloud error reports, and cloud incidents with OTel traces.
  """

  @doc "Returns the current OpenTelemetry trace ID as a 32-character lowercase hex string, or `nil`."
  @spec from_span_context() :: String.t() | nil
  def from_span_context do
    case OpenTelemetry.Tracer.current_span_ctx() do
      :undefined -> nil
      span_ctx -> format(:otel_span.trace_id(span_ctx))
    end
  end

  @doc "Formats a positive integer OpenTelemetry trace ID as a 32-character lowercase hex string."
  @spec format(term()) :: String.t() | nil
  def format(0), do: nil

  def format(trace_id) when is_integer(trace_id) and trace_id > 0 do
    trace_id
    |> Integer.to_string(16)
    |> String.downcase()
    |> String.pad_leading(32, "0")
  end

  def format(_other), do: nil
end
