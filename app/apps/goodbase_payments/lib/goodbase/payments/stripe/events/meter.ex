defmodule GoodBase.Payments.Stripe.Events.Meter do
  @moduledoc """
  Handles asynchronous Stripe Billing Meter error thin events
  (`v1.billing.meter.error_report_triggered`, `v1.billing.meter.no_meter_found`).

  Because Stripe meter validation runs asynchronously and these thin events have
  no `related_object` payload, this module fetches the full v2 event via
  `GET /v2/core/events/:id`, logs the structured error summary, and emits
  `[:goodbase_payments, :meter, :error]` telemetry captured by `DebugLog`.
  """

  require Logger

  alias GoodBase.Payments

  @handled_types [
    "v1.billing.meter.error_report_triggered",
    "v1.billing.meter.no_meter_found"
  ]

  @doc "Returns the Stripe thin event types handled by this module."
  @spec event_types() :: [String.t()]
  def event_types, do: @handled_types

  @doc "Fetches the complete v2 meter error event and records diagnostics."
  @spec handle(map(), keyword()) ::
          :ok | :ignore | {:error, :permanent, term()} | {:error, term()}
  def handle(payload, opts \\ [])

  def handle(%{"id" => event_id, "type" => type} = payload, opts)
      when type in @handled_types and is_binary(event_id) and event_id != "" do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)

    with {:ok, full_event} <- provider.fetch_event(event_id, req_opts) do
      record_meter_error(event_id, type, full_event)
      :ok
    end
  end

  def handle(_payload, _opts), do: :ignore

  defp record_meter_error(event_id, type, full_event) do
    data = full_event["data"] || %{}
    reason = data["reason"] || %{}
    error_count = reason["error_count"] || 0
    error_types = extract_error_codes(reason["error_types"])

    Logger.error(
      "GoodBase.Payments.Stripe.Events.Meter received #{type} (#{event_id}): error_count=#{error_count} codes=#{inspect(error_types)}"
    )

    :telemetry.execute(
      [:goodbase_payments, :meter, :error],
      %{error_count: error_count},
      %{
        event_id: event_id,
        event_type: type,
        error_codes: error_types,
        developer_message_summary: data["developer_message_summary"]
      }
    )
  end

  defp extract_error_codes(list) when is_list(list) do
    list
    |> Enum.map(fn
      %{"code" => code} when is_binary(code) -> code
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp extract_error_codes(_), do: []

  defp request_opts(payload, opts) do
    base = Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])

    case payload["context"] do
      ctx when is_binary(ctx) and ctx != "" -> Keyword.put(base, :context, ctx)
      _ -> base
    end
  end
end
