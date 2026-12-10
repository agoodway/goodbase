defmodule GoodBase.Issues.LoggerHandler do
  @moduledoc """
  Erlang `:logger` handler that captures OTP process crashes (GenServers, Tasks,
  supervisors) outside Phoenix/LiveView request telemetry.

  Installed and removed by `GoodBase.Issues.Supervisor` so deleting the app
  leaves no dangling logger configuration. Ignores logs emitted by
  `GoodBase.Issues.*` itself and skips crashes already recorded by
  `GoodBase.Issues.TelemetryCapture`.
  """

  alias GoodBase.Issues.{Dispatcher, Event, Fingerprint, Sanitizer, TelemetryCapture}

  @handler_id :goodbase_issues_logger_handler

  @doc "Installs the logger handler (idempotent)."
  @spec attach() :: :ok
  def attach do
    _ = :logger.remove_handler(@handler_id)

    case :logger.add_handler(@handler_id, __MODULE__, %{level: :error}) do
      :ok -> :ok
      {:error, _reason} -> :ok
    end
  end

  @doc "Removes the logger handler."
  @spec detach() :: :ok
  def detach do
    _ = :logger.remove_handler(@handler_id)
    :ok
  end

  @doc "Erlang `:logger` handler callback."
  @spec log(:logger.log_event(), :logger.handler_config()) :: :ok
  def log(%{meta: meta}, _config) do
    with false <- internal_log?(meta),
         {:ok, {kind, reason, stacktrace}} <- extract_crash(meta) do
      maybe_dispatch_crash(kind, reason, stacktrace, meta)
    else
      _skip -> :ok
    end
  rescue
    _error -> :ok
  catch
    _kind, _reason -> :ok
  end

  defp maybe_dispatch_crash(kind, reason, stacktrace, meta) do
    {kind, reason, stacktrace} = unwrap_crash(kind, reason, stacktrace)

    if client_error?(kind, reason) do
      :ok
    else
      frames = Sanitizer.format_stacktrace(stacktrace)
      {source_function, source_line} = Fingerprint.source_location(frames)
      kind_str = format_kind(kind, reason, stacktrace)
      fingerprint = Fingerprint.server(kind_str, source_function, source_line)

      if TelemetryCapture.consume_dedup(meta[:pid], fingerprint) do
        :ok
      else
        crash = %{
          kind: kind,
          reason: reason,
          stacktrace: stacktrace,
          kind_str: kind_str,
          source_function: source_function,
          source_line: source_line,
          fingerprint: fingerprint,
          frames: frames
        }

        crash |> build_event(meta) |> Dispatcher.dispatch()
      end
    end
  end

  defp build_event(crash, meta) do
    banner = Exception.format_banner(crash.kind, crash.reason, crash.stacktrace)

    context =
      %{
        "source" => "logger",
        "registered_name" => format_name(meta[:registered_name]),
        "application" => format_app(meta[:application]),
        "mfa" => format_mfa(meta[:mfa]),
        "pid" => format_pid(meta[:pid]),
        "domain" => Enum.map(List.wrap(meta[:domain]), &to_string/1),
        "node" => to_string(node())
      }
      |> then(fn map -> for {k, v} <- map, v != nil, into: %{}, do: {k, v} end)

    %Event{
      source: "server",
      kind: Sanitizer.cap_field(crash.kind_str, "error"),
      reason: Sanitizer.sanitize_message(banner),
      source_line: Sanitizer.cap_field(crash.source_line),
      source_function: Sanitizer.cap_field(crash.source_function),
      fingerprint: crash.fingerprint,
      stacktrace: %{lines: crash.frames},
      context: Sanitizer.sanitize_context(context),
      breadcrumbs: [],
      correlation_id: request_id(meta),
      occurred_at: DateTime.utc_now()
    }
  end

  defp extract_crash(%{crash_reason: {{:nocatch, reason}, stacktrace}})
       when is_list(stacktrace) do
    {:ok, {:throw, reason, stacktrace}}
  end

  defp extract_crash(%{crash_reason: {reason, stacktrace}}) when is_list(stacktrace) do
    {:ok, {:error, reason, stacktrace}}
  end

  defp extract_crash(%{crash_reason: reason}) when not is_nil(reason) do
    {:ok, {:exit, reason, []}}
  end

  defp extract_crash(_meta), do: :skip

  defp unwrap_crash(_kind, %Plug.Conn.WrapperError{} = wrapper, _stack) do
    {wrapper.kind, wrapper.reason, wrapper.stack}
  end

  defp unwrap_crash(kind, reason, stacktrace), do: {kind, reason, stacktrace}

  defp client_error?(:error, reason) do
    Plug.Exception.status(reason) < 500
  rescue
    _error -> false
  end

  defp client_error?(_kind, _reason), do: false

  defp format_kind(:error, reason, stacktrace) do
    %module{} = Exception.normalize(:error, reason, stacktrace)
    inspect(module)
  end

  defp format_kind(kind, _reason, _stacktrace), do: Atom.to_string(kind)

  defp internal_log?(meta) when is_map(meta) do
    internal_module?(meta[:mfa]) or
      internal_name?(meta[:registered_name]) or
      meta[:application] == :goodbase_issues
  end

  defp internal_log?(_meta), do: false

  defp internal_module?({mod, _fun, _arity}) when is_atom(mod), do: issues_module?(mod)
  defp internal_module?(_mfa), do: false

  defp internal_name?(name) when is_atom(name) and not is_nil(name), do: issues_module?(name)
  defp internal_name?(_name), do: false

  defp issues_module?(mod) do
    mod |> Atom.to_string() |> String.starts_with?("Elixir.GoodBase.Issues")
  end

  defp request_id(%{request_id: id}) when is_binary(id) and id != "", do: id
  defp request_id(_meta), do: nil

  defp format_name(name) when is_atom(name) and not is_nil(name), do: inspect(name)
  defp format_name(_name), do: nil

  defp format_app(app) when is_atom(app) and not is_nil(app), do: Atom.to_string(app)
  defp format_app(_app), do: nil

  defp format_mfa({mod, fun, arity}) when is_atom(mod) and is_atom(fun) and is_integer(arity),
    do: "#{inspect(mod)}.#{fun}/#{arity}"

  defp format_mfa(_mfa), do: nil

  defp format_pid(pid) when is_pid(pid), do: inspect(pid)
  defp format_pid(_pid), do: nil
end
