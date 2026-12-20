defmodule GoodBase.IssuesWeb.BrowserErrorMapper do
  @moduledoc """
  Maps and sanitizes browser JavaScript error beacon payloads into normalized
  `GoodBase.Issues.Event` structs.
  """

  alias GoodBase.Issues.{Event, Fingerprint, Sanitizer}

  @max_stack_lines 50
  @max_stack_line_chars 512
  @max_source_position_chars 64

  @doc """
  Converts a decoded browser JSON payload and request metadata into a
  `GoodBase.Issues.Event`. Returns `{:error, :missing_message}` when `message`
  is absent or blank.
  """
  @spec to_event(map(), map()) :: {:ok, Event.t()} | {:error, :missing_message}
  def to_event(payload, request_metadata) when is_map(payload) do
    with {:ok, message} <- extract_message(payload) do
      kind = map_kind(payload["type"])
      source_line = build_source_line(payload)
      stack_lines = extract_stack_lines(payload["stack"])
      top_frame = List.first(stack_lines) || ""
      fingerprint = Fingerprint.browser(kind, source_line, top_frame, normalize_for_fp(message))
      context = build_context(payload, request_metadata)

      {:ok,
       %Event{
         source: "browser",
         kind: kind,
         reason: message,
         source_line: Sanitizer.cap_field(source_line),
         source_function: "(browser)",
         fingerprint: fingerprint,
         stacktrace: %{lines: stack_lines},
         context: Sanitizer.sanitize_context(context),
         breadcrumbs: [],
         correlation_id: request_metadata[:request_id],
         account_id: extract_context_id(payload, "account_id"),
         user_id: extract_context_id(payload, "user_id"),
         occurred_at: DateTime.utc_now()
       }}
    end
  end

  def to_event(_payload, _request_metadata), do: {:error, :missing_message}

  defp extract_message(payload) do
    case payload["message"] do
      value when is_binary(value) ->
        sanitized = Sanitizer.sanitize_message(value)
        if sanitized == "", do: {:error, :missing_message}, else: {:ok, sanitized}

      _other ->
        {:error, :missing_message}
    end
  end

  defp map_kind("unhandledrejection"), do: "javascript_unhandledrejection"
  defp map_kind("promise_rejection"), do: "javascript_unhandledrejection"
  defp map_kind(_other), do: "javascript_uncaught"

  defp build_source_line(payload) do
    source = Sanitizer.sanitize_url(payload["source"] || payload["filename"])
    line = source_position(payload["line"] || payload["lineno"])
    col = source_position(payload["col"] || payload["column"] || payload["colno"])
    format_source_location({source, line, col})
  end

  defp format_source_location({s, l, c}) when is_binary(s) and is_binary(l) and is_binary(c),
    do: "#{s}:#{l}:#{c}"

  defp format_source_location({s, l, _c}) when is_binary(s) and is_binary(l), do: "#{s}:#{l}"
  defp format_source_location({s, _l, _c}) when is_binary(s), do: s
  defp format_source_location(_other), do: "-"

  defp source_position(value) when is_integer(value) and value >= 0, do: Integer.to_string(value)

  defp source_position(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> Sanitizer.cap(trimmed, @max_source_position_chars)
    end
  end

  defp source_position(_other), do: nil

  defp extract_stack_lines(stack) when is_binary(stack) do
    stack
    |> String.split(~r/\r\n|\n|\r/, trim: true)
    |> Enum.take(@max_stack_lines)
    |> Enum.map(&(&1 |> Sanitizer.redact_text() |> Sanitizer.cap(@max_stack_line_chars)))
  end

  defp extract_stack_lines(lines) when is_list(lines) do
    lines
    |> Enum.take(@max_stack_lines)
    |> Enum.flat_map(fn
      line when is_binary(line) ->
        [line |> Sanitizer.redact_text() |> Sanitizer.cap(@max_stack_line_chars)]

      _other ->
        []
    end)
  end

  defp extract_stack_lines(_other), do: []

  defp build_context(payload, request_metadata) do
    base = %{
      "source" => "browser",
      "browser_type" => payload["type"],
      "error_name" => payload["name"],
      "url" => Sanitizer.sanitize_url(payload["url"]),
      "referrer" => Sanitizer.sanitize_url(payload["referrer"]),
      "viewport" => payload["viewport"],
      "language" => payload["language"],
      "timezone" => payload["timezone"],
      "event_id" => payload["event_id"],
      "timestamp" => payload["timestamp"],
      "release" => payload["release"],
      "remote_ip" => request_metadata[:remote_ip],
      "user_agent" => request_metadata[:user_agent]
    }

    base =
      for {key, val} <- base, val != nil, into: %{}, do: {key, val}

    case payload["context"] do
      extra when is_map(extra) -> Map.merge(base, %{"client" => extra})
      _other -> base
    end
  end

  defp extract_context_id(%{"context" => context}, key) when is_map(context) do
    case Map.get(context, key) do
      val when is_binary(val) and val != "" -> val
      _other -> nil
    end
  end

  defp extract_context_id(_payload, _key), do: nil

  defp normalize_for_fp(message) do
    message
    |> String.downcase()
    |> String.replace(
      ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/,
      "<uuid>"
    )
    |> String.replace(~r/\b\d+\b/, "<num>")
  end
end
