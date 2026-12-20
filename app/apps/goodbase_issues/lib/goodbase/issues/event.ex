defmodule GoodBase.Issues.Event do
  @moduledoc """
  Normalized error event shared between local storage and GoodIssues Cloud forwarding.

  Every capture source (Phoenix, LiveView, PgFlow, Logger, browser beacons, and
  manual `GoodBase.Issues.report/3` calls) builds an `Event` once before fan-out,
  so local rows and cloud payloads share the exact same fingerprint, scrubbing,
  and stacktrace shape.
  """

  @type source :: String.t()

  @type t :: %__MODULE__{
          source: source(),
          kind: String.t(),
          reason: String.t(),
          source_line: String.t(),
          source_function: String.t(),
          fingerprint: String.t(),
          stacktrace: %{lines: [map() | String.t()]},
          context: map(),
          breadcrumbs: [String.t()],
          correlation_id: String.t() | nil,
          trace_id: String.t() | nil,
          account_id: String.t() | nil,
          user_id: String.t() | nil,
          occurred_at: DateTime.t()
        }

  @enforce_keys [:source, :kind, :reason, :fingerprint, :occurred_at]
  defstruct [
    :source,
    :kind,
    :reason,
    :fingerprint,
    :correlation_id,
    :trace_id,
    :account_id,
    :user_id,
    :occurred_at,
    source_line: "-",
    source_function: "-",
    stacktrace: %{lines: []},
    context: %{},
    breadcrumbs: []
  ]

  @doc "Converts an event into the request map expected by `GoodissuesEx.create_error/2`."
  @spec to_cloud_payload(t(), String.t()) :: map()
  def to_cloud_payload(%__MODULE__{} = event, project_id) when is_binary(project_id) do
    base = %{
      project_id: project_id,
      kind: event.kind,
      reason: event.reason,
      source_line: event.source_line,
      source_function: event.source_function,
      fingerprint: event.fingerprint,
      context: event.context,
      breadcrumbs: event.breadcrumbs,
      stacktrace: event.stacktrace
    }

    if is_binary(event.trace_id) and event.trace_id != "" do
      Map.put(base, :trace_id, event.trace_id)
    else
      base
    end
  end
end
