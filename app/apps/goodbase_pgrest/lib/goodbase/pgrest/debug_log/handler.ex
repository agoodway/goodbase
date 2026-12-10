defmodule GoodBase.PgRest.DebugLog.Handler do
  @moduledoc """
  `GoodBase.DebugLog.Handler` capturing `[:pgrest, :request, :stop]`, failed
  `[:pgrest, :query, :stop]` (`error_kind != nil`), and
  `[:pgrest, :query, :exception]` telemetry events with the request's
  `account_id` attached from `Logger.metadata/0`.

  PgRest omits SQL bind values from telemetry metadata, so no client filter or
  payload values are stored.
  """

  @behaviour GoodBase.DebugLog.Handler

  @impl true
  def events do
    [
      [:pgrest, :request, :stop],
      [:pgrest, :query, :stop],
      [:pgrest, :query, :exception]
    ]
  end

  @impl true
  def project([:pgrest, :request, :stop], measurements, metadata) do
    status = Map.get(metadata, :status)

    {:ok,
     %{
       level: level_for_status(status),
       account_id: account_id(metadata),
       data: %{
         "method" => Map.get(metadata, :method),
         "resource" => Map.get(metadata, :resource),
         "function" => Map.get(metadata, :function),
         "status" => status,
         "error_code" => Map.get(metadata, :error_code),
         "duration_ms" => duration_ms(Map.get(measurements, :duration))
       }
     }}
  end

  def project([:pgrest, :query, :stop], measurements, %{error_kind: error_kind} = metadata)
      when not is_nil(error_kind) do
    {:ok,
     %{
       level: :error,
       account_id: account_id(metadata),
       data: %{
         "error_kind" => to_string_or_nil(error_kind),
         "params_count" => Map.get(metadata, :params_count),
         "prepared" => Map.get(metadata, :prepared),
         "duration_ms" => duration_ms(Map.get(measurements, :duration))
       }
     }}
  end

  def project([:pgrest, :query, :stop], _measurements, _metadata), do: :ignore

  def project([:pgrest, :query, :exception], measurements, metadata) do
    {:ok,
     %{
       level: :error,
       account_id: account_id(metadata),
       data: %{
         "error_kind" => to_string_or_nil(Map.get(metadata, :kind)),
         "params_count" => Map.get(metadata, :params_count),
         "prepared" => Map.get(metadata, :prepared),
         "duration_ms" => duration_ms(Map.get(measurements, :duration))
       }
     }}
  end

  def project(_event, _measurements, _metadata), do: :ignore

  defp level_for_status(status) when is_integer(status) and status >= 500, do: :error
  defp level_for_status(status) when is_integer(status) and status >= 400, do: :warning
  defp level_for_status(_status), do: :info

  defp account_id(metadata) do
    Map.get(metadata, :account_id) || Keyword.get(Logger.metadata(), :pgrest_account_id)
  end

  defp duration_ms(duration) when is_integer(duration) do
    Float.round(System.convert_time_unit(duration, :native, :microsecond) / 1_000, 3)
  end

  defp duration_ms(_other), do: nil

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(val) when is_atom(val), do: Atom.to_string(val)
  defp to_string_or_nil(val) when is_binary(val), do: val
  defp to_string_or_nil(val), do: inspect(val)
end
