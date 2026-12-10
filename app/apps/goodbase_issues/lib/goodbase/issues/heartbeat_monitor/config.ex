defmodule GoodBase.Issues.HeartbeatMonitor.Config do
  @moduledoc """
  Reads and validates `:goodbase_issues, :heartbeat_monitors` configuration.

  Each monitor defaults to `enabled: false`. Monitors that use `{:mfa, mod, fun, args}`
  require `mod` to be listed under `:goodbase_issues, :heartbeat_allowed_mfa_modules`.
  """

  require Logger

  @default_interval_ms 30_000
  @min_interval_ms 30_000
  @default_timeout_ms 1_000
  @required_keys [:name, :target, :heartbeat_token, :check]

  @type t :: %{
          name: term(),
          target: term(),
          heartbeat_token: String.t(),
          check: :process_alive | {:call, term()} | {:mfa, module(), atom(), list()},
          interval_ms: pos_integer(),
          timeout_ms: pos_integer(),
          metadata: map()
        }

  @doc "Reads enabled, validated heartbeat monitor configs, deduplicated by `:name`."
  @spec read() :: [t()]
  def read do
    Application.get_env(:goodbase_issues, :heartbeat_monitors, [])
    |> List.wrap()
    |> Enum.flat_map(&parse_monitor/1)
    |> deduplicate()
  end

  defp parse_monitor(monitor) when is_list(monitor) do
    if Keyword.get(monitor, :enabled, false) == true do
      validate_monitor(monitor)
    else
      []
    end
  end

  defp parse_monitor(_other), do: []

  defp validate_monitor(monitor) do
    case Enum.filter(@required_keys, fn key -> missing?(Keyword.get(monitor, key)) end) do
      [] ->
        validate_monitor_fields(monitor)

      keys ->
        Logger.warning(
          "GoodBase.Issues.HeartbeatMonitor: Skipping monitor, missing required fields: #{Enum.join(keys, ", ")}"
        )

        []
    end
  end

  defp validate_monitor_fields(monitor) do
    check = Keyword.get(monitor, :check)

    with :ok <- validate_check_shape(check),
         :ok <- validate_interval_ms(Keyword.get(monitor, :interval_ms)),
         :ok <- validate_mfa_allowlist(check) do
      [build_config(monitor)]
    else
      {:error, reason} ->
        Logger.warning(
          "GoodBase.Issues.HeartbeatMonitor: Skipping monitor #{inspect(Keyword.get(monitor, :name))}, #{reason}"
        )

        []
    end
  end

  defp validate_check_shape(:process_alive), do: :ok
  defp validate_check_shape({:call, _message}), do: :ok

  defp validate_check_shape({:mfa, mod, fun, args})
       when is_atom(mod) and is_atom(fun) and is_list(args),
       do: :ok

  defp validate_check_shape(check), do: {:error, "invalid check shape: #{inspect(check)}"}

  defp validate_interval_ms(nil), do: :ok
  defp validate_interval_ms(ms) when is_integer(ms), do: :ok

  defp validate_interval_ms(ms),
    do: {:error, "interval_ms must be an integer, got: #{inspect(ms)}"}

  defp validate_mfa_allowlist({:mfa, mod, _fun, _args}) do
    allowlist = Application.get_env(:goodbase_issues, :heartbeat_allowed_mfa_modules, [])

    cond do
      allowlist == [] ->
        Logger.warning(
          "GoodBase.Issues.HeartbeatMonitor: MFA check uses #{inspect(mod)} but :heartbeat_allowed_mfa_modules is not configured. " <>
            "Set config :goodbase_issues, heartbeat_allowed_mfa_modules: [#{inspect(mod)}] to allow it."
        )

        {:error, "module #{inspect(mod)} not in :heartbeat_allowed_mfa_modules allowlist"}

      mod in allowlist ->
        :ok

      true ->
        {:error, "module #{inspect(mod)} not in :heartbeat_allowed_mfa_modules allowlist"}
    end
  end

  defp validate_mfa_allowlist(_other), do: :ok

  defp deduplicate(monitors) do
    {unique, _seen} =
      Enum.reduce(monitors, {[], MapSet.new()}, fn monitor, {acc, seen} ->
        if MapSet.member?(seen, monitor.name) do
          Logger.warning(
            "GoodBase.Issues.HeartbeatMonitor: Duplicate monitor name #{inspect(monitor.name)}, keeping first"
          )

          {acc, seen}
        else
          {[monitor | acc], MapSet.put(seen, monitor.name)}
        end
      end)

    Enum.reverse(unique)
  end

  defp build_config(monitor) do
    interval_ms =
      monitor
      |> Keyword.get(:interval_ms, @default_interval_ms)
      |> max(@min_interval_ms)

    timeout_ms =
      case Keyword.get(monitor, :timeout_ms, @default_timeout_ms) do
        ms when is_integer(ms) and ms > 0 -> ms
        _other -> @default_timeout_ms
      end

    %{
      name: Keyword.fetch!(monitor, :name),
      target: Keyword.fetch!(monitor, :target),
      heartbeat_token: Keyword.fetch!(monitor, :heartbeat_token),
      check: Keyword.fetch!(monitor, :check),
      interval_ms: interval_ms,
      timeout_ms: timeout_ms,
      metadata: Keyword.get(monitor, :metadata, %{})
    }
  end

  defp missing?(nil), do: true
  defp missing?(""), do: true
  defp missing?(value) when is_binary(value), do: String.trim(value) == ""
  defp missing?(_other), do: false
end
