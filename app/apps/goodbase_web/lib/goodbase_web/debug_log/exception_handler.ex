defmodule GoodBaseWeb.DebugLog.ExceptionHandler do
  @moduledoc """
  Stores unhandled exceptions from requests and LiveViews in the debug log.

  Upstream registers it, with `GoodBaseWeb.DebugLog.MCPHandler`, so the
  debug log screen shows something before a user app captures events of its
  own.

  An exception that answers with a status below 500 (a 404, a bad request)
  is skipped. For the rest an entry holds the kind, the exception module,
  the message and stacktrace, and where it happened: the HTTP method and
  route pattern, or the LiveView module and event name. It also holds the
  current user's id, and the entry's account is the current account, when
  the event carries them: a controller's and a LiveView's exceptions do. A
  request that fails elsewhere is stored without a user or account.

  The message is stored as the exception gives it, so an exception that
  prints a value (a `MatchError`, a `KeyError`) puts that value in the entry.

  Params, the query string, headers, other assigns and the arguments of the
  failing call are never stored.
  """
  @behaviour GoodBase.DebugLog.Handler

  @impl true
  def events do
    [
      [:phoenix, :router_dispatch, :exception],
      [:phoenix, :live_view, :mount, :exception],
      [:phoenix, :live_view, :handle_params, :exception],
      [:phoenix, :live_view, :handle_event, :exception],
      [:phoenix, :live_component, :handle_event, :exception]
    ]
  end

  @impl true
  def project(_event, _measurements, %{kind: _kind, reason: _reason} = metadata) do
    failure = unwrap(metadata)

    if client_error?(failure) do
      :ignore
    else
      {source, assigns} = source(metadata, failure)

      {:ok,
       %{
         level: :error,
         account_id: account_id(assigns),
         data: failure |> describe() |> Map.merge(source) |> Map.merge(user(assigns))
       }}
    end
  end

  def project(_event, _measurements, _metadata), do: :ignore

  # A controller wraps what it raises together with the conn at that point,
  # which has the assigns the router's own conn does not have yet.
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

  defp describe(%{kind: kind, reason: reason, stacktrace: stacktrace}) do
    %{
      "kind" => Atom.to_string(kind),
      "exception" => exception_name(kind, reason, stacktrace),
      "message" => Exception.format_banner(kind, reason, stacktrace),
      "stacktrace" =>
        stacktrace |> Enum.map(&without_arguments/1) |> Exception.format_stacktrace()
    }
  end

  # The top frame of a FunctionClauseError and the like carries the call's
  # arguments, which can be request params. Keep only how many there were.
  defp without_arguments({module, function, arguments, location}) when is_list(arguments),
    do: {module, function, length(arguments), location}

  defp without_arguments(frame), do: frame

  defp exception_name(:error, reason, stacktrace) do
    %module{} = Exception.normalize(:error, reason, stacktrace)
    inspect(module)
  end

  defp exception_name(_kind, _reason, _stacktrace), do: nil

  defp source(%{socket: %{view: view, assigns: assigns}} = metadata, _failure) do
    source = %{"source" => "live_view", "view" => inspect(view), "live_event" => metadata[:event]}

    source =
      case metadata do
        %{component: component} -> Map.put(source, "component", inspect(component))
        _no_component -> source
      end

    {source, assigns}
  end

  defp source(metadata, %{conn: %{method: method, assigns: assigns}}) do
    {%{"source" => "request", "method" => method, "route" => metadata[:route]}, assigns}
  end

  defp source(metadata, _failure) do
    {%{"source" => "request", "method" => nil, "route" => metadata[:route]}, %{}}
  end

  defp user(%{current_scope: %{user: %{id: id}}}), do: %{"user_id" => id}
  defp user(_assigns), do: %{}

  defp account_id(%{current_account: %{id: id}}), do: id
  defp account_id(_assigns), do: nil
end
