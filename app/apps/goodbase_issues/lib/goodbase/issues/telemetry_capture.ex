defmodule GoodBase.Issues.TelemetryCapture do
  @moduledoc """
  Attaches telemetry handlers for Phoenix, LiveView, and PgFlow exceptions and
  forwards normalized events to `GoodBase.Issues.Dispatcher`.

  Records a short-lived `{pid, fingerprint}` stamp in ETS for each captured
  Phoenix/LiveView exception so `GoodBase.Issues.LoggerHandler` does not record
  the follow-up OTP crash log for the same failure a second time.
  """
  use GenServer

  alias GoodBase.Issues.{Dispatcher, Event, Fingerprint, LoggerHandler, Sanitizer}
  alias GoodBaseWeb.ClientIP

  @handler_id "goodbase-issues-telemetry-capture"
  @dedup_table __MODULE__.Dedup
  @dedup_ttl_ms 5_000
  @dedup_max_entries 1_000

  @phoenix_events [
    [:phoenix, :router_dispatch, :exception],
    [:phoenix, :live_view, :mount, :exception],
    [:phoenix, :live_view, :handle_params, :exception],
    [:phoenix, :live_view, :handle_event, :exception],
    [:phoenix, :live_view, :render, :exception],
    [:phoenix, :live_component, :handle_event, :exception],
    [:phoenix, :live_component, :update, :exception]
  ]

  @pgflow_events [
    [:pgflow, :worker, :task, :exception]
  ]

  @doc "Starts the telemetry capture GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Returns the telemetry events this module attaches to."
  @spec events() :: [:telemetry.event_name()]
  def events, do: @phoenix_events ++ @pgflow_events

  @doc """
  Consumes a recent telemetry-capture stamp for `{pid, fingerprint}`.

  Returns `true` if `TelemetryCapture` already recorded this exact crash from
  `pid` within the deduplication window, `false` otherwise.
  """
  @spec consume_dedup(pid() | nil, String.t()) :: boolean()
  def consume_dedup(pid, fingerprint) when is_pid(pid) and is_binary(fingerprint) do
    case :ets.take(@dedup_table, {pid, fingerprint}) do
      [{_key, stamped_at}] ->
        System.monotonic_time(:millisecond) - stamped_at <= @dedup_ttl_ms

      [] ->
        false
    end
  rescue
    ArgumentError -> false
  end

  def consume_dedup(_pid, _fingerprint), do: false

  @doc "Telemetry callback that normalizes and dispatches captured exceptions."
  @spec handle_event(:telemetry.event_name(), map(), map(), map()) :: :ok
  def handle_event([:pgflow, :worker, :task, :exception], measurements, metadata, _config) do
    event = build_pgflow_event(measurements, metadata)
    Dispatcher.dispatch(event)
  rescue
    _error -> :ok
  catch
    _kind, _reason -> :ok
  end

  def handle_event(event_name, _measurements, %{kind: _kind, reason: _reason} = metadata, _config)
      when event_name in @phoenix_events do
    failure = unwrap(metadata)

    if client_error?(failure) do
      :ok
    else
      event = build_phoenix_event(metadata, failure)
      stamp_dedup(self(), event.fingerprint)

      if event_name in [
           [:phoenix, :live_view, :handle_event, :exception],
           [:phoenix, :live_component, :handle_event, :exception]
         ] do
        Dispatcher.dispatch_live_view(event, metadata[:telemetry_span_context])
      else
        Dispatcher.dispatch(event)
      end
    end
  rescue
    _error -> :ok
  catch
    _kind, _reason -> :ok
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    if :ets.info(@dedup_table) == :undefined do
      :ets.new(@dedup_table, [:named_table, :public, :set, write_concurrency: true])
    end

    attach_logger? = Keyword.get(opts, :attach_logger, true)

    _ = :telemetry.detach(@handler_id)
    :ok = :telemetry.attach_many(@handler_id, events(), &__MODULE__.handle_event/4, %{})

    if attach_logger?, do: LoggerHandler.attach()

    {:ok, %{attached: true, attach_logger?: attach_logger?}}
  end

  @impl true
  def terminate(_reason, state) do
    _ = :telemetry.detach(@handler_id)
    if state.attach_logger?, do: LoggerHandler.detach()
    :ok
  end

  defp build_phoenix_event(metadata, failure) do
    frames = Sanitizer.format_stacktrace(failure.stacktrace)
    {source_function, source_line} = Fingerprint.source_location(frames)
    kind = exception_kind(failure.kind, failure.reason, failure.stacktrace)
    reason = exception_reason(failure.kind, failure.reason, failure.stacktrace)
    {source_context, assigns} = phoenix_source_context(metadata, failure)
    correlation_id = correlation_id(failure.conn)
    fingerprint = Fingerprint.server(kind, source_function, source_line)

    %Event{
      source: "server",
      kind: Sanitizer.cap_field(kind, "error"),
      reason: Sanitizer.sanitize_message(reason),
      source_line: Sanitizer.cap_field(source_line),
      source_function: Sanitizer.cap_field(source_function),
      fingerprint: fingerprint,
      stacktrace: %{lines: frames},
      context: Sanitizer.sanitize_context(source_context),
      breadcrumbs: [],
      correlation_id: correlation_id,
      account_id: extract_account_id(assigns),
      user_id: extract_user_id(assigns),
      occurred_at: DateTime.utc_now()
    }
  end

  defp build_pgflow_event(measurements, metadata) do
    flow_slug = to_string(metadata[:flow_slug] || "unknown")
    step_slug = to_string(metadata[:step_slug] || "unknown")
    kind = "PgFlow.TaskError"
    source_function = "#{flow_slug}.#{step_slug}"
    source_line = "-"
    reason = Sanitizer.sanitize_message(metadata[:reason] || "PgFlow task failed")
    fingerprint = Fingerprint.server(kind, source_function, source_line)

    context =
      %{
        "source" => "pgflow",
        "flow_slug" => flow_slug,
        "step_slug" => step_slug,
        "run_id" => metadata[:run_id],
        "worker_id" => metadata[:worker_id],
        "task_index" => metadata[:task_index],
        "duration_ms" => duration_ms(measurements[:duration]),
        "node" => to_string(node())
      }
      |> compact_map()

    %Event{
      source: "server",
      kind: kind,
      reason: reason,
      source_line: source_line,
      source_function: Sanitizer.cap_field(source_function),
      fingerprint: fingerprint,
      stacktrace: %{lines: []},
      context: Sanitizer.sanitize_context(context),
      breadcrumbs: [],
      correlation_id: logger_request_id(),
      occurred_at: DateTime.utc_now()
    }
  end

  defp unwrap(%{reason: %Plug.Conn.WrapperError{} = wrapper}) do
    %{kind: wrapper.kind, reason: wrapper.reason, stacktrace: wrapper.stack, conn: wrapper.conn}
  end

  defp unwrap(metadata) do
    %{
      kind: metadata.kind,
      reason: metadata.reason,
      stacktrace: Map.get(metadata, :stacktrace, []),
      conn: metadata[:conn]
    }
  end

  defp client_error?(%{kind: :error, reason: reason}), do: Plug.Exception.status(reason) < 500
  defp client_error?(_failure), do: false

  defp exception_kind(:error, reason, stacktrace) do
    %module{} = Exception.normalize(:error, reason, stacktrace)
    inspect(module)
  end

  defp exception_kind(kind, _reason, _stacktrace), do: Atom.to_string(kind)

  defp exception_reason(kind, reason, stacktrace) do
    Exception.format_banner(kind, reason, stacktrace)
  end

  defp phoenix_source_context(
         %{socket: %{view: view, assigns: assigns} = socket} = metadata,
         _failure
       ) do
    ctx =
      %{
        "source" => "live_view",
        "view" => inspect(view),
        "live_event" => metadata[:event],
        "live_action" => assigns[:live_action],
        "component" => maybe_inspect(metadata[:component]),
        "uri" => Sanitizer.sanitize_url(metadata[:uri]),
        "params" => live_params(metadata[:params]),
        "socket_id" => Map.get(socket, :id),
        "node" => to_string(node())
      }
      |> compact_map()

    {ctx, assigns}
  end

  defp phoenix_source_context(metadata, %{conn: %Plug.Conn{} = conn}) do
    ctx =
      %{
        "source" => "request",
        "method" => conn.method,
        "host" => conn.host,
        "route" => metadata[:route],
        "request_path" => conn.request_path,
        "query_string" => redacted_query_string(conn.query_string),
        "params" => safe_params(conn.params),
        "plug" => maybe_inspect(metadata[:plug]),
        "plug_opts" => maybe_inspect(metadata[:plug_opts]),
        "remote_ip" => conn |> ClientIP.resolve() |> ClientIP.to_string(),
        "user_agent" => first_req_header(conn, "user-agent"),
        "referer" => Sanitizer.sanitize_url(first_req_header(conn, "referer")),
        "node" => to_string(node())
      }
      |> compact_map()

    {ctx, conn.assigns}
  end

  defp phoenix_source_context(metadata, _failure) do
    {%{"source" => "request", "route" => metadata[:route], "node" => to_string(node())}
     |> compact_map(), %{}}
  end

  defp safe_params(%Plug.Conn.Unfetched{}), do: %{}
  defp safe_params(params) when is_map(params), do: params
  defp safe_params(_other), do: %{}

  defp live_params(params) when is_map(params) and map_size(params) > 0, do: params
  defp live_params(_other), do: nil

  defp redacted_query_string(qs), do: Sanitizer.sanitize_query_string(qs)

  defp first_req_header(conn, header) do
    conn |> Plug.Conn.get_req_header(header) |> List.first()
  end

  defp maybe_inspect(nil), do: nil
  defp maybe_inspect(val), do: inspect(val)

  defp duration_ms(duration) when is_integer(duration) do
    System.convert_time_unit(duration, :native, :millisecond)
  end

  defp duration_ms(_other), do: nil

  defp compact_map(map) do
    for {k, v} <- map, v != nil, into: %{}, do: {k, v}
  end

  defp correlation_id(%Plug.Conn{} = conn) do
    logger_request_id() ||
      conn |> Plug.Conn.get_resp_header("x-request-id") |> List.first() ||
      conn |> Plug.Conn.get_req_header("x-request-id") |> List.first()
  end

  defp correlation_id(_conn), do: logger_request_id()

  defp logger_request_id do
    case Logger.metadata()[:request_id] do
      id when is_binary(id) and id != "" -> id
      _other -> nil
    end
  end

  defp extract_user_id(%{current_scope: %{user: %{id: id}}}), do: id
  defp extract_user_id(_assigns), do: nil

  defp extract_account_id(%{current_account: %{id: id}}), do: id
  defp extract_account_id(%{current_scope: %{account: %{id: id}}}), do: id
  defp extract_account_id(_assigns), do: nil

  defp stamp_dedup(pid, fingerprint) do
    if :ets.info(@dedup_table, :size) >= @dedup_max_entries do
      :ets.delete_all_objects(@dedup_table)
    end

    :ets.insert(@dedup_table, {{pid, fingerprint}, System.monotonic_time(:millisecond)})
    :ok
  rescue
    ArgumentError -> :ok
  end
end
