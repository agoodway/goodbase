defmodule GoodBase.Runtime.Contract.Error do
  @moduledoc """
  Public diagnostics and launcher outcomes. Unknown failures collapse to internal.
  The only additional fields are reviewed per operation and code.
  """

  alias GoodBase.Runtime.Contract.Fields

  @messages %{
    invalid_request: "Check the operation, arguments and limits.",
    invalid_worktree: "Select a valid GoodBase checkout.",
    unsupported_platform: "Local Runtime requires Linux.",
    disabled: "Runtime is disabled.",
    not_running: "Check app selection, enable Runtime and restart.",
    ambiguous_instance: "Run runtime discover and select --instance.",
    discovery_limit: "Pin a known instance or check ownership before cleaning up stale sockets.",
    unsafe_endpoint: "Check local socket ownership and permissions.",
    identity_mismatch: "Check the selected worktree and instance.",
    stale_instance: "Run runtime discover and select a live instance.",
    unsupported_version: "Check the Runtime protocol version.",
    protocol_error: "Invalid Runtime frame.",
    access_denied: "Access denied.",
    unknown_component: "Check the component catalog.",
    process_gone: "Refresh the process list.",
    unsupported: "Unsupported operation.",
    scan_limit: "Narrow the scan or request direct detail.",
    response_too_large: "The result exceeds the response limit.",
    busy: "Runtime is busy.",
    timeout: "Runtime deadline expired.",
    disconnected: "Runtime disconnected.",
    unavailable: "Runtime is unavailable.",
    provider_failed: "Component provider failed.",
    invalid_projection: "Invalid Runtime projection.",
    internal: "Internal Runtime error.",
    scope_too_broad: "Select fewer modules or exact MFAs.",
    snapshot_expired: "Capture a new observation.",
    unsupported_selector: "Choose a supported observation selector.",
    target_not_found: "Wait for the connected target and retry.",
    target_ambiguous: "Select one connected target with a fresh tag.",
    target_busy: "The target already has an active selection.",
    target_lost: "Reconnect and select the target again.",
    capacity: "Observation capacity is exhausted.",
    key_conflict: "Use the original options or a different retry key.",
    invalid_limit: "Check the observation limits.",
    observation_open: "Wait for the observation to seal.",
    observation_expired_or_unknown: "Check the observation ID or capture a new observation.",
    recorder_restarted: "Select the current recorder and capture again.",
    snapshot_changed: "Read the latest sealed revision.",
    snapshot_evicted: "Start a fresh read of the retained history.",
    cursor_expired: "Start a fresh traversal.",
    invalid_cursor: "Check the cursor and original filters.",
    invalid_manifest: "Check the workload manifest and observation IDs.",
    invalid_trial: "Invalid verification trial.",
    invalid_run: "Check the verification run and its digest.",
    evaluator_unavailable: "Run from a trusted checkout with the verification task compiled.",
    output_limit: "The verification result exceeds the output limit.",
    unknown_focus: "Select an invocation in this observation.",
    checkpoint_lost: "The recorder checkpoint expired. Capture a new observation.",
    invalid_selector: "Choose explicit trace modules or exact functions.",
    forbidden: "Runtime permission required.",
    unsupported_otp: "Tracing is unavailable on this OTP release.",
    stale_epoch: "Select an observation in the current recorder epoch.",
    target_gone: "Select a live process or view.",
    scope_mismatch: "Select the target bound to this observation.",
    observation_closed: "Select an open observation with sufficient time remaining.",
    rate_limited: "The Runtime rate limit was reached.",
    request_conflict: "Use the original request or select a new request ID.",
    observation_sink_unavailable: "Trace storage is unavailable.",
    cleanup_unconfirmed: "Trace cleanup could not be confirmed.",
    not_found: "Runtime evidence was not found.",
    history_evicted: "Part of the requested history has expired.",
    code_changed: "Loaded code changed. Plan the trace again.",
    sink_backpressure: "Trace storage could not keep up.",
    limit_exceeded: "Narrow the selection to fit the response limit.",
    invalid_file: "Check the verification file.",
    invalid_policy: "Check the verification policy."
  }
  @retryable [
    :busy,
    :timeout,
    :disconnected,
    :unavailable,
    :target_not_found,
    :target_busy,
    :capacity
  ]

  @doc "Build a safe error from a fixed atom and optional typed details."
  @spec project(term(), term(), term()) :: map()
  def project(operation, code, details \\ %{})

  def project(
        op,
        :scope_too_broad,
        %{"field" => "module", "matched" => count, "limit" => limit} = details
      )
      when op in ["trace.plan", "trace.start"] and map_size(details) == 3 do
    if Fields.count?(count) and Fields.count?(limit) and count > limit do
      Map.merge(base(:scope_too_broad), details)
    else
      base(:invalid_projection)
    end
  end

  def project("diagnose", :snapshot_expired, %{"action" => "capture_again"} = details)
      when map_size(details) == 1,
      do: Map.put(base(:snapshot_expired), "action", "capture_again")

  def project(_, code, details) when details == %{} and is_map_key(@messages, code),
    do: base(code)

  def project(_, _, _), do: base(:internal)

  defp base(code) do
    %{
      "code" => Atom.to_string(code),
      "message" => Map.fetch!(@messages, code),
      "retryable" => code in @retryable
    }
  end

  @doc "Map an executed result or failure to the CLI exit, without treating a failed check as an RPC error."
  @spec exit_code(map()) :: 0..4
  def exit_code(%{"operation" => op, "ok" => ok} = envelope)
      when op in ~w(verify.assert verify.compare verify.freeze) do
    case {ok, envelope["data"], envelope["error"]} do
      {true, %{"status" => "frozen", "exit_code" => 0}, nil} when op == "verify.freeze" ->
        0

      {true, %{"status" => "pass", "exit_code" => 0}, nil} when op != "verify.freeze" ->
        0

      {true, %{"status" => "fail", "exit_code" => 1}, nil} when op != "verify.freeze" ->
        1

      {true, %{"status" => "inconclusive", "exit_code" => 3}, nil} when op != "verify.freeze" ->
        3

      {false, nil, %{"code" => code}}
      when code in ~w(invalid_request invalid_policy invalid_file invalid_manifest invalid_run invalid_trial) ->
        2

      _ ->
        4
    end
  end

  def exit_code(%{"ok" => true}), do: 0
  def exit_code(_), do: 1
end
