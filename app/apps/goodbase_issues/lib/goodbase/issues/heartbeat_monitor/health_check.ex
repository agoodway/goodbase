defmodule GoodBase.Issues.HeartbeatMonitor.HealthCheck do
  @moduledoc """
  Executes configured heartbeat health checks (`:process_alive`, `{:call, msg}`,
  or `{:mfa, mod, fun, args}`) and normalizes outcomes to `{:ok, :healthy}` or
  `{:error, map()}`.
  """

  alias GoodBase.Issues.HeartbeatMonitor.Sanitize

  @doc "Runs the configured health check and returns `{:ok, :healthy}` or `{:error, failure_map}`."
  @spec execute(map()) :: {:ok, :healthy} | {:error, map()}
  def execute(%{check: :process_alive, target: target}) do
    case resolve_pid(target) do
      pid when is_pid(pid) ->
        if Process.alive?(pid) do
          {:ok, :healthy}
        else
          {:error, %{reason: "process_not_alive", target: Sanitize.sanitize(target)}}
        end

      nil ->
        {:error, %{reason: "process_not_found", target: Sanitize.sanitize(target)}}
    end
  end

  def execute(%{check: {:call, message}, target: target, timeout_ms: timeout}) do
    target
    |> GenServer.call(message, timeout)
    |> normalize_call_result()
  catch
    :exit, {:noproc, _details} ->
      {:error, %{reason: "process_not_found", target: Sanitize.sanitize(target)}}

    :exit, {:timeout, _details} ->
      {:error, %{reason: "timeout", target: Sanitize.sanitize(target)}}

    :exit, reason ->
      {:error, %{reason: "exit", detail: Sanitize.sanitize(reason)}}
  end

  def execute(%{check: {:mfa, mod, fun, args}, timeout_ms: timeout}) do
    task =
      Task.Supervisor.async_nolink(GoodBase.Issues.TaskSupervisor, fn ->
        # credo:disable-for-next-line Credo.Check.Refactor.Apply
        apply(mod, fun, args)
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        normalize_mfa_result(result)

      {:exit, reason} ->
        {:error, %{reason: "exit", detail: Sanitize.sanitize(reason)}}

      nil ->
        {:error, %{reason: "timeout", check: Sanitize.sanitize({:mfa, mod, fun, args})}}
    end
  end

  defp normalize_call_result(:ok), do: {:ok, :healthy}
  defp normalize_call_result({:ok, _value}), do: {:ok, :healthy}

  defp normalize_call_result(other),
    do: {:error, %{reason: "unhealthy_reply", reply: Sanitize.sanitize(other)}}

  defp normalize_mfa_result(:ok), do: {:ok, :healthy}
  defp normalize_mfa_result(true), do: {:ok, :healthy}
  defp normalize_mfa_result({:ok, _value}), do: {:ok, :healthy}
  defp normalize_mfa_result(false), do: {:error, %{reason: "check_returned_false"}}
  defp normalize_mfa_result({:error, reason}), do: {:error, %{reason: Sanitize.sanitize(reason)}}

  defp normalize_mfa_result(other),
    do: {:error, %{reason: "unexpected_return", value: Sanitize.sanitize(other)}}

  defp resolve_pid(pid) when is_pid(pid), do: pid
  defp resolve_pid(name) when is_atom(name), do: Process.whereis(name)

  defp resolve_pid({:global, name}) do
    case :global.whereis_name(name) do
      :undefined -> nil
      pid -> pid
    end
  end

  defp resolve_pid({:via, registry, name}) do
    case registry.whereis_name(name) do
      :undefined -> nil
      pid -> pid
    end
  end

  defp resolve_pid(_other), do: nil
end
