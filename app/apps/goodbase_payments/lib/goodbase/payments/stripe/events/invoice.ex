defmodule GoodBase.Payments.Stripe.Events.Invoice do
  @moduledoc """
  Handles Stripe v2 thin events for invoices (`v1.invoice.*`).

  Refetches the invoice via `related_object.url` under an advisory lock and
  delegates to `GoodBase.Payments.Sync.sync_invoice/2`.
  """

  alias GoodBase.Payments
  alias GoodBase.Payments.{Sync, UsageReporter}

  @handled_types [
    "v1.invoice.created",
    "v1.invoice.paid",
    "v1.invoice.payment_failed",
    "v1.invoice.payment_action_required",
    "v1.invoice.finalized"
  ]

  @doc "Returns the Stripe thin event types handled by this module."
  @spec event_types() :: [String.t()]
  def event_types, do: @handled_types

  @doc "Processes a thin `v1.invoice.*` event."
  @spec handle(map(), keyword()) ::
          :ok | :ignore | {:error, :permanent, term()} | {:error, term()}
  def handle(payload, opts \\ [])

  def handle(
        %{"type" => type, "related_object" => %{"id" => inv_id, "url" => url}} = payload,
        opts
      )
      when type in @handled_types and is_binary(inv_id) and is_binary(url) do
    provider = Keyword.get_lazy(opts, :provider, &Payments.provider/0)
    req_opts = request_opts(payload, opts)

    with {:ok, raw_invoice} <- provider.fetch_resource(url, req_opts) do
      lock_key = Sync.lock_key_for_resource(raw_invoice, "invoice:" <> inv_id)

      Sync.with_sync_lock(lock_key, opts, fn ->
        sync_invoice_and_flush(type, raw_invoice, payload["id"], req_opts, opts)
      end)
    end
  end

  def handle(_payload, _opts), do: :ignore

  defp sync_invoice_and_flush(type, raw_invoice, event_id, req_opts, opts) do
    with {:ok, invoice} <-
           Sync.sync_invoice(
             raw_invoice,
             Keyword.merge(opts, event_type: type, event_id: event_id, lock: false)
           ),
         :ok <- maybe_flush_draft_usage(type, raw_invoice, invoice, req_opts, opts) do
      :ok
    end
  end

  defp maybe_flush_draft_usage(
         "v1.invoice.created",
         %{"status" => "draft"},
         invoice,
         req_opts,
         opts
       ) do
    flush_opts =
      opts
      |> Keyword.merge(req_opts)
      |> maybe_put_closing_now(invoice.period_end)

    case UsageReporter.flush_account(invoice.account_id, flush_opts) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_flush_draft_usage(_type, _raw, _invoice, _req_opts, _opts), do: :ok

  defp maybe_put_closing_now(opts, %DateTime{} = period_end) do
    Keyword.put_new(opts, :now, DateTime.add(period_end, -1, :second))
  end

  defp maybe_put_closing_now(opts, _period_end), do: opts

  defp request_opts(payload, opts) do
    base = Keyword.take(opts, [:secret_key, :api_version, :base_url, :req_options])

    case payload["context"] do
      ctx when is_binary(ctx) and ctx != "" -> Keyword.put(base, :context, ctx)
      _ -> base
    end
  end
end
