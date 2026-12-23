defmodule GoodBase.Payments.Stripe.Events.Charge do
  @moduledoc """
  Handles Stripe v2 thin events for charges, refunds, and disputes
  (`v1.charge.refunded`, `v1.refund.*`, and `v1.charge.dispute.*`).

  Refetches the authoritative charge, refund, or dispute under an advisory lock
  and updates matching mirrored one-time `GoodBase.Payments.Order` records.
  Events belonging to recurring subscription invoices rather than one-time
  orders return `:ignore`.
  """

  require Logger

  alias GoodBase.Payments
  alias GoodBase.Payments.{Orders, Sync}

  @refund_types [
    "v1.refund.created",
    "v1.refund.succeeded",
    "v1.refund.failed"
  ]

  @dispute_types [
    "v1.charge.dispute.created",
    "v1.charge.dispute.closed"
  ]

  @handled_types ["v1.charge.refunded" | @refund_types ++ @dispute_types]

  @doc "Returns the Stripe thin event types handled by this module."
  @spec event_types() :: [String.t()]
  def event_types, do: @handled_types

  @doc "Processes a thin charge, refund, or dispute event."
  @spec handle(map(), keyword()) ::
          :ok | :ignore | {:error, :permanent, term()} | {:error, term()}
  def handle(payload, opts \\ [])

  def handle(
        %{
          "type" => "v1.charge.refunded",
          "related_object" => %{"id" => charge_id, "url" => url}
        } = payload,
        opts
      )
      when is_binary(charge_id) and is_binary(url) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)

    with {:ok, charge} <- provider.fetch_resource(url, req_opts) do
      sync_charge_refund_locked(charge, charge_id, payload, opts)
    end
  end

  def handle(
        %{
          "type" => type,
          "related_object" => %{"id" => refund_id, "url" => url}
        } = payload,
        opts
      )
      when type in @refund_types and is_binary(refund_id) and is_binary(url) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)
    fetch_url = append_expansion(url, "charge")

    with {:ok, refund} <- provider.fetch_resource(fetch_url, req_opts) do
      handle_refund(type, refund, provider, req_opts, payload, opts)
    end
  end

  def handle(
        %{
          "type" => type,
          "related_object" => %{"id" => dispute_id, "url" => url}
        } = payload,
        opts
      )
      when type in @dispute_types and is_binary(dispute_id) and is_binary(url) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)

    with {:ok, dispute} <- provider.fetch_resource(url, req_opts) do
      sync_dispute_locked(dispute, dispute_id, type, payload, opts)
    end
  end

  def handle(_payload, _opts), do: :ignore

  defp handle_refund("v1.refund.failed", refund, _provider, _req_opts, payload, _opts) do
    Logger.warning(
      "GoodBase.Payments.Stripe.Events.Charge refund failed (#{payload["id"]}): refund=#{refund["id"]} reason=#{inspect(refund["failure_reason"])}"
    )

    :ok
  end

  defp handle_refund(
         _type,
         %{"charge" => %{"id" => charge_id} = charge},
         _provider,
         _req_opts,
         payload,
         opts
       ) do
    sync_charge_refund_locked(charge, charge_id, payload, opts)
  end

  defp handle_refund(_type, %{"charge" => charge_id}, provider, req_opts, payload, opts)
       when is_binary(charge_id) and charge_id != "" do
    path = "/v1/charges/#{URI.encode_www_form(charge_id)}"

    with {:ok, charge} <- provider.fetch_resource(path, req_opts) do
      sync_charge_refund_locked(charge, charge_id, payload, opts)
    end
  end

  defp handle_refund(_type, _refund, _provider, _req_opts, _payload, _opts), do: :ignore

  defp sync_charge_refund_locked(charge, charge_id, payload, opts) do
    lock_key = Sync.lock_key_for_resource(charge, "charge:" <> charge_id)

    Sync.with_sync_lock(lock_key, opts, fn ->
      case Orders.sync_charge_refund(charge, Keyword.put(opts, :event_id, payload["id"])) do
        {:ok, result} -> to_handler_result(result)
        error -> error
      end
    end)
  end

  defp sync_dispute_locked(dispute, dispute_id, type, payload, opts) do
    lock_key = Sync.lock_key_for_resource(dispute, "dispute:" <> dispute_id)

    Sync.with_sync_lock(lock_key, opts, fn ->
      case Orders.sync_dispute(dispute, type, Keyword.put(opts, :event_id, payload["id"])) do
        {:ok, result} -> to_handler_result(result)
        error -> error
      end
    end)
  end

  defp to_handler_result(:ignored), do: :ignore
  defp to_handler_result(_order), do: :ok

  defp append_expansion(url, field) do
    sep = if String.contains?(url, "?"), do: "&", else: "?"
    url <> sep <> "expand[]=#{URI.encode_www_form(field)}"
  end

  defp request_opts(payload, opts) do
    base = Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])

    case payload["context"] do
      ctx when is_binary(ctx) and ctx != "" -> Keyword.put(base, :context, ctx)
      _ -> base
    end
  end
end
