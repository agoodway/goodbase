defmodule GoodBase.Payments.Telemetry do
  @moduledoc """
  DebugLog event list, metadata redaction, and Telemetry metrics for
  `apps/goodbase_payments`.
  """

  import Telemetry.Metrics

  @redacted_keys MapSet.new(~w(
    secret secret_key api_key authorization client_secret url hosted_invoice_url invoice_pdf
  ))

  @telemetry_events [
    [:goodbase_payments, :stripe, :request, :stop],
    [:goodbase_payments, :stripe, :request, :exception],
    [:goodbase_payments, :event, :stop],
    [:goodbase_payments, :meter, :error]
  ]

  @doc "Returns the telemetry events registered with `GoodBase.DebugLog`."
  @spec debug_log_events() :: [[atom()]]
  def debug_log_events, do: @telemetry_events

  @doc "Redacts secret values and tokenized URLs from telemetry or debug metadata."
  @spec sanitize_metadata(map()) :: map()
  def sanitize_metadata(metadata) when is_map(metadata) do
    Map.new(metadata, fn {k, v} ->
      key_str = k |> to_string() |> String.downcase()

      cond do
        MapSet.member?(@redacted_keys, key_str) ->
          {k, "[REDACTED]"}

        is_binary(v) and secret_like?(v) ->
          {k, "[REDACTED]"}

        is_map(v) ->
          {k, sanitize_metadata(v)}

        true ->
          {k, v}
      end
    end)
  end

  @doc "Returns `Telemetry.Metrics` definitions for Stripe requests and webhook events."
  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    [
      summary("goodbase_payments.stripe.request.stop.duration",
        unit: {:native, :millisecond},
        tags: [:api, :method, :status, :result]
      ),
      counter("goodbase_payments.stripe.request.exception.count",
        event_name: [:goodbase_payments, :stripe, :request, :exception],
        tags: [:api, :method]
      ),
      summary("goodbase_payments.event.stop.duration",
        unit: {:native, :millisecond},
        tags: [:event_type, :result]
      ),
      counter("goodbase_payments.meter.error.count",
        event_name: [:goodbase_payments, :meter, :error],
        tags: [:event_type]
      )
    ]
  end

  defp secret_like?(value) do
    String.starts_with?(value, ["rk_", "sk_", "whsec_", "Bearer "]) or
      String.contains?(value, "cs_live_") or
      String.contains?(value, "cs_test_")
  end
end
